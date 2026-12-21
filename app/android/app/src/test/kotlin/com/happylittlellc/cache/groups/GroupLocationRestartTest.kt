package com.happylittlellc.cache.groups

import org.json.JSONObject
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class GroupLocationRestartTest {
    private val sharing = JSONObject("""{"enabled":true}""")
    private val active = """{"location":{"on":true,"background":true}}"""
    private val groups = JSONObject("""{"groups":[$active]}""")

    @Test
    fun restoresExistingSettingsWithoutAnUpgradeMarker() {
        assertTrue(GroupLocationRestartReceiver.hasOptedInGroup(sharing, null, groups, 100))
        assertFalse(GroupLocationRestartReceiver.hasOptedInGroup(JSONObject(), null, groups, 100))
        val priorDefault = JSONObject("""{"groups":[{"location":{"on":true}}]}""")
        assertFalse(GroupLocationRestartReceiver.hasOptedInGroup(sharing, null, priorDefault, 100))
    }

    @Test
    fun honorsBothGroupsOffSwitchesAndPauses() {
        val layoutOff = JSONObject("""{"modulesOn":["ask"]}""")
        val groupsOff = JSONObject("""{"off":true,"groups":[$active]}""")
        val paused = JSONObject("""{"paused_until":18446744073709551615,"groups":[$active]}""")
        val temporary = JSONObject("""{"groups":[{"location":{"on":true,"background":true,"paused_until":110}}]}""")
        assertFalse(GroupLocationRestartReceiver.hasOptedInGroup(sharing, layoutOff, groups, 100))
        assertFalse(GroupLocationRestartReceiver.hasOptedInGroup(sharing, null, groupsOff, 100))
        assertFalse(GroupLocationRestartReceiver.hasOptedInGroup(sharing, null, paused, 100))
        assertFalse(GroupLocationRestartReceiver.hasOptedInGroup(sharing, null, temporary, 100))
        assertTrue(GroupLocationRestartReceiver.hasOptedInGroup(sharing, null, temporary, 110))
    }
}
