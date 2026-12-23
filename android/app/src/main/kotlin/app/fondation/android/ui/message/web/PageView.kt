package app.fondation.android.ui.message.web

import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView

/** What a page of a message tells the view around it. */
interface PageEvents {
    fun failed() {}
    /** The page tried to go elsewhere. True: it was stopped and handled. */
    fun left(url: String, byUser: Boolean): Boolean = false
}

/**
 * A page given as a text, alone: no file, no storage, no address of its own. It never replaces
 * itself: a link goes to [PageEvents.left].
 */
@SuppressLint("SetJavaScriptEnabled")
fun isolatedPage(context: Context, events: () -> PageEvents): WebView = WebView(context).apply {
    setBackgroundColor(Color.TRANSPARENT)
    isVerticalScrollBarEnabled = false
    settings.apply {
        javaScriptEnabled = true
        allowFileAccess = false
        allowContentAccess = false
        domStorageEnabled = false
        setGeolocationEnabled(false)
        setSupportMultipleWindows(false)
        cacheMode = android.webkit.WebSettings.LOAD_NO_CACHE
    }
    webViewClient = object : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            if (!request.isForMainFrame || request.url.scheme == "about") return false
            events().left(request.url.toString(), request.hasGesture())
            return true
        }
        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) { if (request.isForMainFrame) events().failed() }
        // Without an answer here, a page that crashes takes the whole app with it.
        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean { events().failed(); return true }
    }
}

fun WebView.show(html: String) = loadDataWithBaseURL(null, html, "text/html", "utf-8", null)

/** An HTML visual. Its links open in the browser, when the user taps them. */
@Composable
fun PageView(html: String, modifier: Modifier = Modifier, onFailed: () -> Unit) {
    AndroidView(
        { context ->
            val events = object : PageEvents {
                override fun failed() = onFailed()
                override fun left(url: String, byUser: Boolean): Boolean {
                    if (byUser && (url.startsWith("http://") || url.startsWith("https://"))) runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                    return true
                }
            }
            isolatedPage(context) { events }.apply { show(html) }
        },
        modifier, onRelease = { it.destroy() },
    )
}
