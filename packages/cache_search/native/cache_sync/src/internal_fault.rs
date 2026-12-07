//! Internal-build local controls only. Never carried in a peer protocol.
use std::sync::{Arc,Mutex};
use serde_json::{json,Value};
use cache_rns::internal_fault::FaultGate;
#[derive(Default)]
pub(crate) struct Control {current:Mutex<Option<Arc<FaultGate>>>}
impl Control {
    pub(crate) fn call(&self,args:&Value,mut targets:Vec<Arc<FaultGate>>)->Value {
        targets.truncate(16);
        let reject=|code|json!({"schemaVersion":1,"enabled":true,"ok":false,"code":code});
        let mut current=self.current.lock().unwrap();
        if let Some(old)=current.as_ref(){if !targets.iter().any(|g|Arc::ptr_eq(g,old)){old.retire();}}
        let receipt=match args.get("action").and_then(Value::as_str){
            Some("status")=>current.as_ref().and_then(|g|g.terminal()),
            Some("arm")=>{
                let Some(alias)=args.get("targetAlias").and_then(Value::as_u64)else{return reject("invalid_target");};
                let Some(target)=targets.iter().find(|g|g.alias()==alias).cloned()else{return reject("invalid_target");};
                let Some(ms)=args.get("durationMs").and_then(Value::as_u64).filter(|n|(1..=60_000).contains(n))else{return reject("invalid_duration");};
                let after=match args.get("afterBytes"){None=>0,Some(v)=>match v.as_u64(){Some(n)=>n,None=>return reject("invalid_duration")}};
                if after>67_108_864{return reject("invalid_duration");}
                if current.as_ref().is_some_and(|g|g.active().is_some()){return reject("capacity");}
                let r=match target.arm(ms,after){Ok(r)=>r,Err(code)=>return reject(code)};
                if let Some(old)=current.take(){if !Arc::ptr_eq(&old,&target){old.release_current();}}
                *current=Some(target);Some(r)
            },
            Some("release")=>{
                let Some(id)=args.get("actionId").and_then(Value::as_u64)else{return reject("stale_action");};
                let Some(gate)=current.as_ref()else{return reject("stale_action");};
                match gate.release(id){Ok(r)=>Some(r),Err(code)=>return reject(code)}
            },
            _=>return reject("invalid_action"),
        };
        let mut out=json!({"schemaVersion":1,"enabled":true,"ok":true,"targets":targets.iter().map(|g|g.target()).collect::<Vec<_>>(),"active":current.as_ref().and_then(|g|g.active())});
        if let Some(receipt)=receipt{out["receipt"]=receipt.json();}out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use cache_rns::internal_fault::Kind;
    #[test]
    fn malformed_threshold_never_becomes_immediate_loss(){
        let control=Control::default();let gate=FaultGate::new(Kind::Bluetooth).unwrap();
        for value in [json!(-1),json!(1.5),json!("1"),Value::Null]{
            let answer=control.call(&json!({"action":"arm","targetAlias":gate.alias(),"durationMs":1000,"afterBytes":value}),vec![gate.clone()]);
            assert_eq!(answer["code"],"invalid_duration");assert!(gate.active().is_none());
        }
    }
    #[test]
    fn one_gate_cannot_be_rearmed_or_replaced_and_terminal_receipt_survives_status(){
        let control=Control::default();let a=FaultGate::new(Kind::Bluetooth).unwrap();let b=FaultGate::new(Kind::WifiRns).unwrap();
        let targets=vec![a.clone(),b.clone()];
        let first=control.call(&json!({"action":"arm","targetAlias":a.alias(),"durationMs":1000,"afterBytes":100}),targets.clone());
        assert_eq!(first["active"]["state"],"waiting");
        for target in [&a,&b]{assert_eq!(control.call(&json!({"action":"arm","targetAlias":target.alias(),"durationMs":1000}),targets.clone())["code"],"capacity");}
        a.observe_accepted(100);assert!(a.drop_bytes(false,20));
        let released=control.call(&json!({"action":"release","actionId":first["active"]["actionId"]}),targets.clone());
        let status=control.call(&json!({"action":"status"}),targets);
        assert!(status["active"].is_null());assert_eq!(status["receipt"]["state"],"released");assert_eq!(status["receipt"]["txDrops"],20);
        for key in ["requestedAtMonotonicMs","armedAtMonotonicMs","expiresAtMonotonicMs","endedAtMonotonicMs"]{assert_eq!(status["receipt"][key],released["receipt"][key]);}
    }
}
