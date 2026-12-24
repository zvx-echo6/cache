package com.happylittlellc.cache.groups

import android.Manifest
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import com.happylittlellc.cache.location.SharedLocationService
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Robolectric
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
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

    @Test
    fun permissionLostBeforeStartStillCompletesTheForegroundHandoff() {
        val controller = Robolectric.buildService(SharedLocationService::class.java).create()
        val service = controller.get()
        assertFalse(GroupLocationRestore.hasAlwaysPermission(service))
        assertEquals(
            Service.START_NOT_STICKY,
            service.onStartCommand(Intent(GroupLocationRestartReceiver.RESTORE), 0, 1),
        )
        val shadow = shadowOf(service)
        assertNotNull(shadow.lastForegroundNotification)
        assertTrue(shadow.isStoppedBySelf)
        assertFalse(SharedLocationService.groupSharingRunning)
        controller.destroy()
    }

    @Test
    fun postsOneResumeNoticeUntilCacheIsInFront() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val notifications = app.getSystemService(NotificationManager::class.java)
        GroupLocationRestore.cacheResumed()
        try {
            GroupLocationRestore.deferStart(app)
            assertTrue(GroupLocationRestore.waitingForResume)
            assertEquals(1, notifications.activeNotifications.size)
            notifications.cancelAll()
            GroupLocationRestore.deferStart(app)
            assertEquals(0, notifications.activeNotifications.size)

            GroupLocationRestore.cacheResumed()
            assertFalse(GroupLocationRestore.waitingForResume)
            GroupLocationRestore.deferStart(app)
            assertEquals(1, notifications.activeNotifications.size)
        } finally {
            GroupLocationRestore.cacheResumed()
            notifications.cancelAll()
        }
    }

    @Test
    fun refusedStartInFrontRetriesOnceThenFailsWithoutNoticeOrResumeFlag() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val notifications = app.getSystemService(NotificationManager::class.java)
        GroupLocationRestore.cacheResumed()
        GroupLocationRestore.setInFront(true)
        try {
            assertEquals(GroupLocationRestore.Refusal.RETRY, GroupLocationRestore.onStartRefused(app, false))
            assertEquals(GroupLocationRestore.Refusal.FAIL, GroupLocationRestore.onStartRefused(app, true))
            assertFalse(GroupLocationRestore.waitingForResume)
            assertEquals(0, notifications.activeNotifications.size)
        } finally {
            GroupLocationRestore.setInFront(false)
            GroupLocationRestore.cacheResumed()
            notifications.cancelAll()
        }
    }

    @Test
    fun refusedStartInFrontClearsAStaleResumeFlag() {
        val app = RuntimeEnvironment.getApplication()
        GroupLocationRestore.setInFront(false)
        GroupLocationRestore.deferStart(app)
        assertTrue(GroupLocationRestore.waitingForResume)
        GroupLocationRestore.setInFront(true)
        try {
            assertEquals(GroupLocationRestore.Refusal.RETRY, GroupLocationRestore.onStartRefused(app, false))
            assertFalse(GroupLocationRestore.waitingForResume)
        } finally {
            GroupLocationRestore.setInFront(false)
            GroupLocationRestore.cacheResumed()
        }
    }

    @Test
    fun refusedStartInBackgroundStillDefersWithOneNotice() {
        val app = RuntimeEnvironment.getApplication()
        shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val notifications = app.getSystemService(NotificationManager::class.java)
        GroupLocationRestore.cacheResumed()
        GroupLocationRestore.setInFront(false)
        try {
            assertEquals(GroupLocationRestore.Refusal.DEFER, GroupLocationRestore.onStartRefused(app, false))
            assertEquals(GroupLocationRestore.Refusal.DEFER, GroupLocationRestore.onStartRefused(app, true))
            assertTrue(GroupLocationRestore.waitingForResume)
            assertEquals(1, notifications.activeNotifications.size)
        } finally {
            GroupLocationRestore.cacheResumed()
            notifications.cancelAll()
        }
    }
}
