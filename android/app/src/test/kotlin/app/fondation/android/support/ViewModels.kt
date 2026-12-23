package app.fondation.android.support

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.TestDispatcher
import kotlinx.coroutines.test.resetMain

/**
 * Ends the work of [models], then gives the main dispatcher back. Work still on an IO thread comes
 * back through the main dispatcher: without the wait it lands after the reset, and the next test fails.
 */
@OptIn(ExperimentalCoroutinesApi::class)
fun endViewModels(dispatcher: TestDispatcher, scope: CoroutineScope, models: List<ViewModel>) {
    models.forEach { it.viewModelScope.cancel() }
    val end = System.nanoTime() + 5_000_000_000L
    while (models.any { it.viewModelScope.coroutineContext[Job]?.isCompleted == false }) {
        dispatcher.scheduler.advanceUntilIdle()
        check(System.nanoTime() < end) { "a view model still works after its test" }
        Thread.sleep(1)
    }
    Dispatchers.resetMain()
    scope.cancel()
}
