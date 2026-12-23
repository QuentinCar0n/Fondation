package app.fondation.android.ui.shell

import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.tween
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import app.fondation.android.R
import app.fondation.android.data.LocalSettings
import app.fondation.android.data.SettingKeys
import app.fondation.android.data.SettingsStore
import app.fondation.android.data.rememberSetting
import app.fondation.android.ui.components.FondationPage
import app.fondation.android.ui.components.PageTitle
import app.fondation.android.ui.components.RoundBarButton
import app.fondation.android.ui.components.SearchField
import app.fondation.android.ui.components.Segments
import app.fondation.android.ui.symbols.Sym
import app.fondation.android.ui.theme.Motion
import uniffi.fondation_client_core.NavigationSection
import uniffi.fondation_client_core.navigationSections

/** Text of the search field of the page that holds this list, and the room its header takes. */
data class PageSearch(val query: String = "", val padding: androidx.compose.foundation.layout.PaddingValues = androidx.compose.foundation.layout.PaddingValues())

val LocalPageSearch = compositionLocalOf { PageSearch() }

/** The list the PR / Issues tab shows: the last choice, or the only section that is on. */
fun SettingsStore.showsIssues(): Boolean {
    val shown = navigationSections(text(SettingKeys.HIDDEN_TABS))
    return NavigationSection.ISSUES in shown && (NavigationSection.PULL_REQUESTS !in shown || text(SettingKeys.REVIEW_SECTION) == "issues")
}

/**
 * Pull requests and issues share a page: the choice at the top, a search field on demand. The
 * lists themselves are the screens [Route.PullRequestList] and [Route.IssueList]; they read
 * [LocalPageSearch].
 */
@Composable
fun ReviewPage(navigator: Navigator, onSectionChange: () -> Unit = {}) {
    val settings = LocalSettings.current
    val issues = rememberSetting { showsIssues() }
    val both = rememberSetting { navigationSections(text(SettingKeys.HIDDEN_TABS)) }.let { NavigationSection.ISSUES in it && NavigationSection.PULL_REQUESTS in it }
    var searching by rememberSaveable { mutableStateOf(false) }
    var query by rememberSaveable { mutableStateOf("") }
    val focus = remember { FocusRequester() }
    LaunchedEffect(searching) { if (searching) runCatching { focus.requestFocus() } }
    val prs = stringResource(R.string.pull_requests)
    val issuesTitle = stringResource(R.string.issues)
    FondationPage(
        title = {
            if (searching) SearchField(query, { query = it }, stringResource(R.string.search), minHeight = 44, focus = focus)
            else if (both) Segments(
                listOf(false to prs, true to issuesTitle), issues,
                { settings.set(SettingKeys.REVIEW_SECTION, if (it) "issues" else "prs"); onSectionChange() },
                Modifier.widthIn(max = 236.dp), label = stringResource(R.string.pull_requests_or_issues), size = 13, height = 36,
            )
            else PageTitle(if (issues) issuesTitle else prs, size = 18, weight = FontWeight.Bold)
        },
        actions = {
            RoundBarButton(
                if (searching) Sym.Close else Sym.Search, stringResource(if (searching) R.string.close_search else R.string.search),
                { if (searching) { searching = false; query = "" } else searching = true },
            )
        },
    ) { padding ->
        Crossfade(issues, animationSpec = tween(Motion.FADE_MS), label = "lists") { showIssues ->
            CompositionLocalProvider(LocalPageSearch provides PageSearch(query, padding)) {
                Box(Modifier.fillMaxSize()) { RouteContent(if (showIssues) Route.IssueList else Route.PullRequestList, navigator) }
            }
        }
    }
}
