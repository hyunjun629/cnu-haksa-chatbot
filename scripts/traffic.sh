#!/usr/bin/env bash
# 모니터링 확인용 테스트 트래픽 발생 (AWS CloudShell에서 실행)
#   사용법: bash scripts/traffic.sh          (ROUNDS=3 이 기본, 약 3~4분)
#   단계 A 정상 질문 → B 잘못된 요청(400) → C 요청 제한 확인(429) 순서로 보내고 결과를 요약한다.
#   결과 파일: results/traffic_result.json
set -euo pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8 PYTHONIOENCODING=utf-8

STACK_NAME="${STACK_NAME:-cnu-haksa-dev}"
REGION="${REGION:-ap-northeast-2}"
cd "$(dirname "$0")/.."
mkdir -p results
API_URL="$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" \
  --query "Stacks[0].Outputs[?OutputKey=='ApiUrl'].OutputValue" --output text)"

python3 - "$API_URL" "${ROUNDS:-3}" <<'PY'
import json, sys, time, urllib.request, urllib.error
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone, timedelta

api, rounds = sys.argv[1], int(sys.argv[2])
KST = timezone(timedelta(hours=9))
now = lambda: datetime.now(KST).strftime("%Y-%m-%d %H:%M:%S")

# 학생이 실제로 물을 만한 질문 (관련 질문 + 문서에 없는 질문, 학번·학과 선택 포함)
QUESTIONS = [
    ("수강신청 정정 기간은 언제야?", None, None),
    ("휴학은 최대 몇 학기까지 할 수 있어?", None, None),
    ("복수전공 신청 자격이 뭐야?", None, None),
    ("교내 장학금 종류 알려줘", None, None),
    ("근로장학금 신청 기간이 언제야?", None, None),
    ("졸업하려면 몇 학점 들어야 해?", "2024", "컴퓨터융합학부"),
    ("졸업하려면 몇 학점 들어야 해?", "2022", "컴퓨터융합학부"),
    ("계절학기는 몇 학점까지 들을 수 있어?", None, None),
    ("복학 신청은 언제 해야 해?", None, None),
    ("학사 담당 부서 전화번호 알려줘", None, None),
    ("학식 메뉴 알려줘", None, None),
    ("기숙사 신청은 어떻게 해?", None, None),
]


def call(method, path, body=None, raw=None):
    data = raw if raw is not None else (json.dumps(body, ensure_ascii=False).encode() if body is not None else None)
    req = urllib.request.Request(api + path, data=data, method=method, headers={"Content-Type": "application/json"})
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            status, payload = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, payload = e.code, e.read()
    except Exception as e:  # 네트워크 오류도 기록
        return {"path": path, "status": 0, "ms": int((time.time() - t0) * 1000), "error": str(e)}
    ms = int((time.time() - t0) * 1000)
    try:
        j = json.loads(payload or b"{}")
    except ValueError:
        j = {}
    return {"path": path, "status": status, "ms": ms, "answered": j.get("answered"),
            "requestId": j.get("requestId"), "topScore": (j.get("retrieval") or {}).get("topScore")}


def pct(vals, p):
    vals = sorted(vals)
    return vals[min(len(vals) - 1, int(round(p / 100 * (len(vals) - 1))))] if vals else 0


def summary(name, rows):
    codes = {}
    for r in rows:
        codes[r["status"]] = codes.get(r["status"], 0) + 1
    ms = [r["ms"] for r in rows if r["status"] == 200]
    line = f"[{name}] 요청 {len(rows)}건 | 상태 코드 " + ", ".join(f"{k}: {v}건" for k, v in sorted(codes.items()))
    if ms:
        line += f" | 응답 시간(200) 평균 {sum(ms) // len(ms)}ms, p50 {pct(ms, 50)}ms, p90 {pct(ms, 90)}ms, 최대 {max(ms)}ms"
    print(line)
    return {"name": name, "requests": len(rows), "status": codes,
            "ms": {"avg": sum(ms) // len(ms) if ms else None, "p50": pct(ms, 50), "p90": pct(ms, 90), "max": max(ms) if ms else None}}


result = {"api": api, "start": now(), "phases": []}
print(f"시작 {result['start']} (KST)  API: {api}\n")

# A. 정상 질문: 동시 2명이 질문하는 상황 (요청 제한 초당 5건 안쪽)
print(f"A. 정상 질문 {len(QUESTIONS)}개 x {rounds}회 전송 중...")
jobs = [(q, y, d) for _ in range(rounds) for (q, y, d) in QUESTIONS]
with ThreadPoolExecutor(max_workers=2) as ex:
    a_rows = list(ex.map(lambda x: call("POST", "/chat", {"question": x[0], "admitYear": x[1], "dept": x[2]}), jobs))
ans = sum(1 for r in a_rows if r.get("answered"))
result["phases"].append(summary("A 정상 질문", a_rows))
print(f"    답변 {ans}건 / 근거 부족 {sum(1 for r in a_rows if r.get('answered') is False)}건\n")

# B. 잘못된 요청: 입력 검증이 400으로 막는지 확인
print("B. 잘못된 요청 전송 중...")
time.sleep(2)
bad = []
for _ in range(3):
    for args in ((("POST", "/chat"), {"body": {"question": "   "}}),                      # 빈 질문
                 (("POST", "/chat"), {"body": {"question": "가" * 501}}),                # 500자 초과
                 (("POST", "/chat"), {"raw": b"not json"}),                               # JSON 아님
                 (("POST", "/feedback"), {"body": {"requestId": "x", "helpful": "yes"}})):  # 피드백 형식 오류
        bad.append(call(*args[0], **args[1]))
        time.sleep(0.3)  # 요청 제한(초당 5건)에 걸리지 않게 간격을 둔다
result["phases"].append(summary("B 잘못된 요청", bad))
print()

# C. 요청 제한: /health에 40건을 동시에 보내 API Gateway 요청 제한(초당 5건, 버스트 10건)이 동작하는지 확인
print("C. 동시 요청 40건 전송 중 (/health)...")
time.sleep(2)
with ThreadPoolExecutor(max_workers=40) as ex:
    c_rows = list(ex.map(lambda _: call("GET", "/health"), range(40)))
result["phases"].append(summary("C 동시 요청", c_rows))

result["end"] = now()
result["chat"] = a_rows
json.dump(result, open("results/traffic_result.json", "w"), ensure_ascii=False, indent=1)
print(f"\n종료 {result['end']} (KST) — CloudWatch 지표는 1~3분 뒤에 대시보드에 나타납니다.")
PY
