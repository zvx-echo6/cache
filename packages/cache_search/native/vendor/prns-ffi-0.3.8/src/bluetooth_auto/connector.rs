//! Optional lifecycle forwarding; no event queue and no identity or packet inspection.
use std::sync::{Arc,Mutex};
use std::sync::atomic::{AtomicU8,Ordering};
use std::time::Instant;
pub type Observer=Arc<dyn Fn(Instant)+Send+Sync>;
#[derive(Default)]
pub struct NativeHooks {observer:Mutex<Option<Observer>>,central:AtomicU8,peripheral:AtomicU8}
impl NativeHooks {
    pub fn set_observer(&self,observer:Observer){*self.observer.lock().unwrap_or_else(std::sync::PoisonError::into_inner)=Some(observer);}
    pub fn changed(&self,observed:Instant){let observer=self.observer.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();if let Some(observer)=observer{observer(observed);}}
    pub fn power(&self,central:bool,powered:bool,observed:Instant){let state=if central{&self.central}else{&self.peripheral};let new=if powered{2}else{1};if state.swap(new,Ordering::AcqRel)!=new{self.changed(observed);}}
}
