package app.fondation.android.ui

import androidx.compose.runtime.Composable
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory
import app.fondation.android.AppGraph
import app.fondation.android.ui.registry.ScreenScope

/**
 * The view model of the page on screen, made once from the dependencies of the app. It lives as
 * long as its page is on the stack. Give a [key] when a page holds several of one type.
 */
@Composable
inline fun <reified VM : ViewModel> ScreenScope.areaViewModel(key: String? = null, crossinline create: (AppGraph) -> VM): VM =
    viewModel(key = key, factory = viewModelFactory { initializer { create(graph) } })
