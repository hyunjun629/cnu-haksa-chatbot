#!/usr/bin/env bash
# 운영 기록 집계: DynamoDB 대화·피드백 로그를 읽어 사용 현황과 처리 결과를 요약한다.
#   사용법: bash scripts/ops_report.sh            (최근 24시간)
#          HOURS=72 bash scripts/ops_report.sh   (기간 변경)
#   결과 파일: results/ops_report.json
set -euo pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8 PYTHONIOENCODING=utf-8

STACK_NAME="${STACK_NAME:-cnu-haksa-dev}"
REGION="${REGION:-ap-northeast-2}"
cd "$(dirname "$0")/.."
mkdir -p results
TABLE="$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='ChatLogTableName'].OutputValue" --output text)"

python3 -c "import boto3" 2>/dev/null || pip3 install --user -q boto3

python3 - "$TABLE" "$REGION" "${HOURS:-24}" <<'PY'
import json, sys
from collections import Counter
from datetime import datetime, timedelta, timezone
import boto3

table, region, hours = sys.argv[1], sys.argv[2], int(sys.argv[3])
since = datetime.now(timezone.utc) - timedelta(hours=hours)
items, kwargs = [], {}
db = boto3.resource("dynamodb", region_name=region).Table(table)
while True:
    page = db.scan(**kwargs)
    items += page["Items"]
    if "LastEvaluatedKey" not in page:
        break
    kwargs["ExclusiveStartKey"] = page["LastEvaluatedKey"]

def recent(it):
    try:
        return datetime.fromisoformat(it.get("createdAt", "")) >= since
    except ValueError:
        return False

chats = [i for i in items if i.get("type") == "chat" and recent(i)]
fbs = [i for i in items if i.get("type") == "feedback" and recent(i)]

def pct(vals, p):
    vals = sorted(vals)
    return vals[min(len(vals) - 1, int(round(p / 100 * (len(vals) - 1))))] if vals else 0

print(f"기간: 최근 {hours}시간 (테이블 {table}, 전체 저장 항목 {len(items)}건)\n")
print(f"질문 {len(chats)}건")
reasons = Counter(i.get("reason", "-") for i in chats)
label = {"answered": "답변", "low_score": "근거 부족(기준 점수 미만, 모델 호출 없음)", "model_no_answer": "근거 부족(모델 판단)"}
by_reason = {}
for r, c in reasons.most_common():
    lat = [int(i["latencyMs"]) for i in chats if i.get("reason") == r and "latencyMs" in i]
    sc = [float(i["topScore"]) for i in chats if i.get("reason") == r and i.get("topScore")]
    by_reason[r] = {"count": c, "avgMs": sum(lat) // len(lat) if lat else None, "p90Ms": pct(lat, 90),
                    "maxMs": max(lat) if lat else None, "avgTopScore": round(sum(sc) / len(sc), 3) if sc else None}
    print(f"  {label.get(r, r)}: {c}건 ({c / len(chats) * 100:.0f}%) | 처리 시간 평균 {by_reason[r]['avgMs']}ms, "
          f"p90 {by_reason[r]['p90Ms']}ms, 최대 {by_reason[r]['maxMs']}ms | 평균 최고 점수 {by_reason[r]['avgTopScore']}")
lat = [int(i["latencyMs"]) for i in chats if "latencyMs" in i]
if lat:
    print(f"  전체 처리 시간: 평균 {sum(lat) // len(lat)}ms, p50 {pct(lat, 50)}ms, p90 {pct(lat, 90)}ms, 최대 {max(lat)}ms")
filt = Counter("학번·학과 선택" if i.get("admitYear") or i.get("dept") not in ("", "None", None) else "선택 없음" for i in chats)
print("  조건 선택: " + ", ".join(f"{k} {v}건" for k, v in filt.items()))
src = Counter(t for i in chats for t in i.get("sourceTitles", []))
print("\n많이 인용된 문서")
for t, c in src.most_common(9):
    print(f"  {c:>3}회  {t}")
print("\n근거 부족으로 끝난 질문 (중복 제외)")
nb = Counter(i.get("question", "") for i in chats if not i.get("answered"))
for q, c in nb.most_common(15):
    print(f"  {c:>3}회  {q}")
helpful = sum(1 for f in fbs if f.get("helpful") is True)
print(f"\n피드백 {len(fbs)}건: 도움됨 {helpful}건, 도움 안 됨 {len(fbs) - helpful}건")
json.dump({"hours": hours, "chats": len(chats), "byReason": by_reason,
           "latency": {"avg": sum(lat) // len(lat) if lat else None, "p50": pct(lat, 50), "p90": pct(lat, 90), "max": max(lat) if lat else None},
           "filters": filt, "sources": src.most_common(), "noBasisQuestions": nb.most_common(),
           "feedback": {"total": len(fbs), "helpful": helpful}},
          open("results/ops_report.json", "w"), ensure_ascii=False, indent=1, default=str)
PY
