// SPDX-License-Identifier: AGPL-3.0-or-later
package pl.personal.chatloom.wear.data

import android.app.Application
import android.content.ComponentName
import android.content.pm.PackageManager
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class PhoneBackServiceTest {
    @Test
    fun itIsOffExceptWhileAMessageWaits() {
        val app = RuntimeEnvironment.getApplication()
        val component = ComponentName(app, PhoneBackService::class.java)
        val inManifest = app.packageManager.getServiceInfo(component, PackageManager.MATCH_DISABLED_COMPONENTS)
        assertFalse(inManifest.enabled)

        PhoneBackService.listen(app, true)
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_ENABLED, app.packageManager.getComponentEnabledSetting(component))
        PhoneBackService.listen(app, false)
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DEFAULT, app.packageManager.getComponentEnabledSetting(component))
    }
}
