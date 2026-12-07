package org.xinutec.health

import android.net.ConnectivityManager
import android.webkit.WebView
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.xinutec.shell.ShellConfig
import org.xinutec.shell.WebDebugging
import org.xinutec.shell.WebShellActivity

/**
 * The health dashboard — the Angular app served at [HEALTH_URL], in the fleet's
 * shared [WebShellActivity]. The site is behind a login (Nextcloud OAuth); the
 * WebView keeps the session cookie, so it's a one-time sign-in.
 *
 * Nothing here but what the app is: everything a wrapper does lives in the shell.
 */
class MainActivity : WebShellActivity() {
    override val shell =
        ShellConfig(
            url = HEALTH_URL,
            // The dashboard plus the Nextcloud login hop — without the second, the
            // OAuth round-trip would be ejected to the browser and the app could
            // never sign in again. Everything else opens in the real browser.
            allowedHosts = setOf("health.xinutec.org", NC_HOST),
            // Forward the web app's console (console.log/warn/error and uncaught JS
            // errors) to logcat: `adb logcat -s HealthWeb`.
            consoleTag = "HealthWeb",
            // Expose the WebView to the Chrome DevTools protocol over adb
            // (chrome://inspect, or scripts/webview-inspect.py): live console, DOM,
            // network and JS evaluation against the running dashboard. Gated to
            // debuggable builds so a release build never opens itself to inspection.
            webDebugging = WebDebugging.DEBUG_BUILDS,
        )

    /**
     * `NetworkBridge`: the page asks `{"op":"unmetered"}` and is answered `"true"`
     * or `"false"`. The page fetches map data only on an unmetered link, and
     * behind a VPN its own `navigator.connection` says only "unknown"; Android
     * judges the VPN by the network under it. Bound to the app's own origin and
     * main frame, so nothing else the WebView loads can ask.
     */
    override fun onWebViewCreated(web: WebView) {
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) return
        WebViewCompat.addWebMessageListener(web, "NetworkBridge", setOf(HEALTH_ORIGIN)) {
            _,
            message,
            origin,
            isMainFrame,
            proxy,
            ->
            if (isMainFrame && origin.toString() == HEALTH_ORIGIN && message.data == UNMETERED_OP) {
                val cm = getSystemService(ConnectivityManager::class.java)
                proxy.postMessage((cm != null && !cm.isActiveNetworkMetered).toString())
            }
        }
    }

    private companion object {
        // The health dashboard (HTTPS, behind a Nextcloud-OAuth login).
        const val HEALTH_URL = "https://health.xinutec.org/"
        const val HEALTH_ORIGIN = "https://health.xinutec.org"
        const val UNMETERED_OP = """{"op":"unmetered"}"""

        // The Nextcloud identity provider the login bounces through.
        const val NC_HOST = "dash.xinutec.org"
    }
}
