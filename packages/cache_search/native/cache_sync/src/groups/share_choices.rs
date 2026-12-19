//! Local share choices use the current roster even when every peer is offline.

use super::*;
use crate::circles::choices::{self, ChoiceError};

pub(crate) fn call(inner: &Inner, method: &str, args: &Value) -> Result<Value> {
    let reply = || {
        if !inner.group_exchange {
            return Err(ChoiceError::ExchangeOff);
        }
        // Keep this lock through the catalogue transaction. Roster changes,
        // leave and the device's Groups switch take the same lock.
        let saved = inner.groups.saved.lock().unwrap();
        if saved.off {
            return Err(ChoiceError::GroupsOff);
        }
        if inner.stop.load(Ordering::Relaxed) {
            return Err(ChoiceError::Unavailable);
        }
        let id = group_arg(args).map_err(|_| ChoiceError::NotMember)?;
        let group = saved
            .get(&id)
            .filter(|g| g.chain.head().member(&inner.device.public()).is_some())
            .ok_or(ChoiceError::NotMember)?;
        choices::call(&inner.circles, group, method, args)
    };
    Ok(reply().unwrap_or_else(ChoiceError::json))
}
