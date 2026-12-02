//! Default-off acceptance byte gate. No transport status or failure callback is changed.
use std::sync::{Arc,Mutex};
use std::sync::atomic::{AtomicBool,AtomicU64,Ordering};
use std::time::{Instant,SystemTime,UNIX_EPOCH};
use serde_json::{json,Value};
const MAX_SAFE:u64=(1u64<<53)-1;
static NEXT:AtomicU64=AtomicU64::new(1);
fn next()->Option<u64>{NEXT.try_update(Ordering::Relaxed,Ordering::Relaxed,|n|(n<MAX_SAFE).then_some(n+1)).ok()}
#[derive(Clone,Copy,Debug)]
pub enum Kind {Bluetooth,IrohIp,WifiRns,EntryRns}
impl Kind {fn name(self)->&'static str {match self{Self::Bluetooth=>"bluetooth",Self::IrohIp=>"iroh_ip",Self::WifiRns=>"wifi_rns",Self::EntryRns=>"entry_rns"}}}
#[derive(Clone)]
pub struct Receipt {pub id:u64,pub target:u64,pub state:&'static str,requested:u64,after:u64,observed:u64,wait_until:u64,duration:u64,armed:Option<u64>,expires:Option<u64>,ended:Option<u64>,tx:u64,rx:u64,clock:u64,anchor:u64,seen:u64}
impl Receipt {
    pub fn json(&self)->Value{json!({"actionId":self.id,"targetAlias":self.target,"state":self.state,"clock":{"id":self.clock,"unixAnchorMs":self.anchor,"monotonicAnchorMs":0},"requestedAtUnixMs":self.anchor.saturating_add(self.requested),"requestedAtMonotonicMs":self.requested,"afterBytes":self.after,"observedBytes":self.observed,"waitingExpiresAtMonotonicMs":self.wait_until,"durationMs":self.duration,"armedAtUnixMs":self.armed.map(|m|self.anchor.saturating_add(m)),"armedAtMonotonicMs":self.armed,"expiresAtMonotonicMs":self.expires,"observedAtMonotonicMs":self.seen,"endedAtMonotonicMs":self.ended,"remainingMs":if self.state=="waiting"{self.wait_until.saturating_sub(self.seen)}else if self.state=="armed"{self.expires.unwrap().saturating_sub(self.seen)}else{0},"txDrops":self.tx,"rxDrops":self.rx})}
}
#[derive(Default)]
struct State {active:Option<Receipt>,last:Option<Receipt>}
pub struct FaultGate {alias:u64,kind:Kind,origin:Instant,anchor:u64,retired:AtomicBool,state:Mutex<State>}
impl std::fmt::Debug for FaultGate {fn fmt(&self,f:&mut std::fmt::Formatter<'_>)->std::fmt::Result{f.debug_struct("InternalAcceptanceGate").field("alias",&self.alias).finish()}}
impl FaultGate {
    pub fn new(kind:Kind)->Option<Arc<Self>>{let origin=Instant::now();let anchor=SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64;Some(Arc::new(Self{alias:next()?,kind,origin,anchor,retired:AtomicBool::new(false),state:Mutex::new(State::default())}))}
    fn now(&self)->u64{self.origin.elapsed().as_millis().min(MAX_SAFE as u128) as u64}
    pub fn alias(&self)->u64{self.alias}
    pub fn target(&self)->Value{json!({"alias":self.alias,"kind":self.kind.name()})}
    fn settle(s:&mut State,state:&'static str,ended:u64,now:u64)->Option<Receipt>{let mut r=s.active.take()?;r.state=state;r.ended=Some(ended);r.seen=now;s.last=Some(r.clone());Some(r)}
    fn expire(&self,s:&mut State,now:u64){if let Some(r)=s.active.as_ref(){let end=if r.state=="waiting"{r.wait_until}else{r.expires.unwrap()};if now>=end{Self::settle(s,"expired",end,now);}}}
    pub fn arm(&self,millis:u64,after:u64)->Result<Receipt,&'static str>{
        if !(1..=60_000).contains(&millis){return Err("invalid_duration");}
        if after>67_108_864{return Err("invalid_duration");}
        if self.retired.load(Ordering::Acquire){return Err("invalid_target");}
        let mut s=self.state.lock().unwrap();let now=self.now();self.expire(&mut s,now);if s.active.is_some(){return Err("capacity");}let id=next().ok_or("capacity")?;
        let r=Receipt{id,target:self.alias,state:if after==0{"armed"}else{"waiting"},requested:now,after,observed:0,wait_until:now+60_000,duration:millis,armed:(after==0).then_some(now),expires:(after==0).then_some(now+millis),ended:None,tx:0,rx:0,clock:self.alias,anchor:self.anchor,seen:now};
        s.active=Some(r.clone());s.last=Some(r.clone());Ok(r)
    }
    pub fn release(&self,id:u64)->Result<Receipt,&'static str>{let mut s=self.state.lock().unwrap();let now=self.now();self.expire(&mut s,now);if s.active.as_ref().is_some_and(|a|a.id==id){return Ok(Self::settle(&mut s,"released",now,now).unwrap());}s.last.as_ref().filter(|r|r.id==id).cloned().ok_or("stale_action")}
    pub fn release_current(&self){let mut s=self.state.lock().unwrap();let now=self.now();Self::settle(&mut s,"released",now,now);}
    pub fn retire(&self){self.retired.store(true,Ordering::Release);let mut s=self.state.lock().unwrap();let now=self.now();Self::settle(&mut s,"target_retired",now,now);}
    pub fn active(&self)->Option<Value>{let mut s=self.state.lock().unwrap();let now=self.now();self.expire(&mut s,now);s.active.as_mut().map(|r|{r.seen=now;r.json()})}
    pub fn terminal(&self)->Option<Receipt>{let mut s=self.state.lock().unwrap();let now=self.now();self.expire(&mut s,now);if s.active.is_some(){None}else{s.last.as_ref().cloned().map(|mut r|{r.seen=now;r})}}
    /// Only call AFTER actual backend acceptance/receive. Polling, blocked sends and logical retries are not progress.
    pub fn observe_accepted(&self,bytes:usize){let mut s=self.state.lock().unwrap();let now=self.now();self.expire(&mut s,now);if let Some(r)=s.active.as_mut(){if r.state=="waiting"{r.observed=r.observed.saturating_add(bytes as u64).min(MAX_SAFE);if r.observed>=r.after{r.state="armed";r.armed=Some(now);r.expires=Some(now+r.duration);r.seen=now;}}}}
    /// Actual DATA/datagram loss below protocol retry/auth, no callback or fabricated progress.
    pub fn drop_bytes(&self,receive:bool,bytes:usize)->bool{let mut s=self.state.lock().unwrap();let now=self.now();self.expire(&mut s,now);let Some(r)=s.active.as_mut().filter(|r|r.state=="armed")else{return false;};let count=if receive{&mut r.rx}else{&mut r.tx};*count=count.saturating_add(bytes as u64).min(MAX_SAFE);true}
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn accepted_threshold_activates_once_and_real_expiry_never_renews(){
        let gate=FaultGate::new(Kind::Bluetooth).unwrap();let first=gate.arm(100,8).unwrap().json();
        assert!(!gate.drop_bytes(false,8));gate.observe_accepted(7);
        assert_eq!(gate.active().unwrap()["state"],"waiting");
        gate.observe_accepted(1);assert!(gate.drop_bytes(false,9));
        let armed=gate.active().unwrap();assert_eq!(armed["requestedAtMonotonicMs"],first["requestedAtMonotonicMs"]);
        assert!(armed["armedAtMonotonicMs"].is_u64());
        std::thread::sleep(std::time::Duration::from_millis(110));
        assert!(!gate.drop_bytes(true,10));assert!(gate.active().is_none());
        let ended=gate.terminal().unwrap().json();assert_eq!(ended["state"],"expired");assert_eq!(ended["endedAtMonotonicMs"],armed["expiresAtMonotonicMs"]);assert_eq!(ended["txDrops"],9);assert_eq!(ended["rxDrops"],0);
    }
    #[test]
    fn waiting_expiry_and_retired_incarnation_never_drop_or_transfer_to_replacement(){
        let mut gate=FaultGate::new(Kind::Bluetooth).unwrap();gate.arm(60_000,100).unwrap();
        Arc::get_mut(&mut gate).unwrap().origin-=std::time::Duration::from_secs(61);
        assert!(!gate.drop_bytes(false,100));let expired=gate.terminal().unwrap().json();assert_eq!(expired["state"],"expired");assert!(expired["armedAtMonotonicMs"].is_null());
        gate.arm(10,0).unwrap();gate.retire();assert!(!gate.drop_bytes(false,100));assert_eq!(gate.terminal().unwrap().state,"target_retired");
        let replacement=FaultGate::new(Kind::Bluetooth).unwrap();assert_ne!(replacement.alias(),gate.alias());assert!(!replacement.drop_bytes(false,100));assert!(gate.arm(10,0).is_err());
    }
}
