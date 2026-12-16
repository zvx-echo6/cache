#!/usr/bin/env python3
"""Offline-first strict request builder/replayer for the Idaho name review."""
import argparse, hashlib, json, math, pathlib, sys

SCHEMA = {"type":"object","additionalProperties":False,"required":["items"],"properties":{"items":{"type":"array","items":{"type":"object","additionalProperties":False,"required":["id","decision","ipa","context_dependent"],"properties":{"id":{"type":"string"},"decision":{"enum":["read","uncertain"]},"ipa":{"type":["string","null"]},"context_dependent":{"type":"boolean"}}}}}}
PROMPT = "For each public place or road name, give the ordinary local English reading a driver would recognize. Use only the supplied name and coarse context; do not use tools or web lookup. Return one result for every supplied id and no other keys. Use Joe-compatible eSpeak IPA with stress. If evidence is weak or context changes the reading, abstain with decision=uncertain and ipa=null."
SYMBOLS_PATH = (
    pathlib.Path(__file__).resolve().parents[2]
    / "packages/cache_search/native/cache_regions/src/voice_names/joe_symbols.txt"
)
LETTERS, MODIFIERS = SYMBOLS_PATH.read_text(encoding="utf-8").splitlines()
PHONE = frozenset(LETTERS + MODIFIERS)
SPEECH_SYMBOLS = frozenset(LETTERS)

def valid_ipa(ipa):
    return (
        isinstance(ipa, str)
        and all(SPEECH_SYMBOLS.intersection(unit) and PHONE.issuperset(unit)
                for unit in ipa.split(" "))
        and len(ipa.encode("utf-8")) <= 256
    )

def batches(items, size=50):
    if not 1 <= size <= 50: raise ValueError("batch size must be 1..50")
    for start in range(0, len(items), size):
        group=items[start:start+size]
        contexts=[]; seen=set()
        for row in group:
            for admin in row.get("admin",[]):
                if admin not in seen: contexts.append(admin); seen.add(admin)
        yield {"contexts":contexts,"items":group}

def validate(reply, ids):
    if not isinstance(reply,dict) or set(reply)!={"items"} or not isinstance(reply["items"],list): raise ValueError("malformed reply envelope")
    got=[]
    for item in reply["items"]:
        if not isinstance(item,dict) or set(item)!={"id","decision","ipa","context_dependent"}: raise ValueError("malformed result item")
        got.append(item["id"])
        if item["decision"] not in ("read","uncertain"): raise ValueError("invalid decision")
        if item["decision"]=="uncertain" and item["ipa"] is not None: raise ValueError("abstention must have null ipa")
        if item["decision"]=="read" and not valid_ipa(item["ipa"]): raise ValueError("invalid phone string")
        if not isinstance(item["context_dependent"],bool): raise ValueError("invalid context flag")
    if len(got)!=len(set(got)) or set(got)!=set(ids): raise ValueError("missing, repeated, or foreign ids")
    return reply["items"]

def guard_cost(items, cap_usd, input_per_million, output_per_million, output_tokens_per_item=128):
    if cap_usd is None or not math.isfinite(cap_usd) or cap_usd <= 0:
        raise ValueError("a positive finite cost cap is required")
    for flag, price in (("--input-price", input_per_million), ("--output-price", output_per_million)):
        if price is None or not math.isfinite(price) or price <= 0:
            raise ValueError(f"{flag} must be a positive finite price per million tokens")
    if output_tokens_per_item <= 0:
        raise ValueError("--max-output-tokens must be positive")
    input_tokens=sum((len(json.dumps(row,ensure_ascii=False))+3)//4 for row in items)
    output_tokens=len(items)*output_tokens_per_item
    worst=input_tokens*input_per_million/1_000_000+output_tokens*output_per_million/1_000_000
    if worst > cap_usd: raise ValueError(f"projected maximum ${worst:.6f} exceeds cap ${cap_usd:.6f}")
    return worst

def run(args):
    source=json.loads(pathlib.Path(args.items).read_text(encoding="utf-8")); pending=list(source)
    if args.mode=="live":
        try: guard_cost(pending,args.cap_usd,args.input_price,args.output_price,args.max_output_tokens)
        except ValueError as exc: raise SystemExit(f"refusing live mode: {exc}")
        raise SystemExit("live transport is intentionally not implemented in this approved offline task")
    if not args.responses: raise SystemExit("offline replay requires --responses")
    responses=json.loads(pathlib.Path(args.responses).read_text(encoding="utf-8")); batches_out=list(batches(pending,args.batch_size))
    requests=[{"prompt":PROMPT,"response_schema":SCHEMA,"contexts":b["contexts"],"items":b["items"]} for b in batches_out]
    requests_path=args.requests_out or args.out+".requests.json"
    pathlib.Path(requests_path).write_text(json.dumps(requests,ensure_ascii=False,sort_keys=True,indent=2)+"\n",encoding="utf-8")
    if len(responses)!=len(batches_out): raise SystemExit("response batch count mismatch")
    decisions=[]; ledger={"mode":"offline-replay","items_sha256":hashlib.sha256(pathlib.Path(args.items).read_bytes()).hexdigest(),"schema_sha256":hashlib.sha256(json.dumps(SCHEMA,sort_keys=True,separators=(",",":")).encode()).hexdigest(),"prompt_sha256":hashlib.sha256(PROMPT.encode()).hexdigest(),"usage":{"input_tokens":0,"output_tokens":0,"cost_usd":0},"batches":[],"decisions":[]}
    for batch,response in zip(batches_out,responses):
        ids=[x["id"] for x in batch["items"]]
        try: valid=validate(response,ids); status="accepted"
        except ValueError as exc: valid=[];status=f"rejected:{exc}"
        ledger["batches"].append({"ids":ids,"contexts":batch["contexts"],"status":status,"raw":response})
        decisions.extend(valid)
    ledger["decisions"]=decisions
    pathlib.Path(args.out).write_text(json.dumps(ledger,ensure_ascii=False,sort_keys=True,indent=2)+"\n",encoding="utf-8")
    if any(not x["status"].startswith("accepted") for x in ledger["batches"]): return 2
    return 0

def main():
    p=argparse.ArgumentParser();p.add_argument("--items",required=True);p.add_argument("--responses");p.add_argument("--out",required=True);p.add_argument("--requests-out");p.add_argument("--mode",choices=("replay","live"),default="replay");p.add_argument("--cap-usd",type=float);p.add_argument("--input-price",type=float);p.add_argument("--output-price",type=float);p.add_argument("--max-output-tokens",type=int,default=128);p.add_argument("--batch-size",type=int,default=50)
    try:return run(p.parse_args())
    except (OSError,ValueError,json.JSONDecodeError) as e:print(e,file=sys.stderr);return 2
if __name__=="__main__":sys.exit(main())
