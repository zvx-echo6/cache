//! Local share choices use the current roster even when every peer is offline.

use super::*;
use crate::circles::choices::{self, ChoiceError};

pub(crate) fn call(inner: &Inner, method: &str, args: &Value) -> Result<Value> {
    if !inner.group_exchange {
        return Ok(ChoiceError::ExchangeOff.json());
    }
    // Take the inventory snapshot before holding either lock. Switching off
    // shares nothing, so it can skip the read entirely.
    let books = (method == "group_share_state"
        || (args["kind"] == "notebooks" && args["draft"]["enabled"].as_bool() == Some(true)))
    .then(|| inner.circles.read_choice_notebooks())
    .and_then(Result::ok);
    let reply = || {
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
        choices::call(&inner.circles, group, method, args, books.as_ref())
    };
    Ok(match reply() {
        Ok(reply) => reply.json(),
        Err(error) => error.json(),
    })
}
