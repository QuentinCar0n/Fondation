//! One browser serves every tab of a daemon, and it belongs to the runtime that started it. The tests
//! of a file run in parallel, each with its own daemon but in one process: they share one runtime,
//! so that the end of one test does not cut the browser of the others. `on_one_runtime!(a, b)` makes
//! tests of the async functions `a` and `b`.

use std::future::Future;
use std::sync::{LazyLock, Mutex, MutexGuard, PoisonError};

use tokio::runtime::Runtime;

static RUNTIME: LazyLock<Runtime> = LazyLock::new(|| Runtime::new().unwrap());
static RUNNING: Mutex<usize> = Mutex::new(0);

fn running() -> MutexGuard<'static, usize> {
    RUNNING.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The last test stops the browser: nothing else does when the process ends.
struct Test;

impl Drop for Test {
    fn drop(&mut self) {
        let mut running = running();
        *running -= 1;
        if *running == 0 {
            fondation_browser::stop_all_browsers();
        }
    }
}

macro_rules! on_one_runtime {
    ($($test:ident),+ $(,)?) => {
        mod browser {
            $(#[test]
            fn $test() {
                crate::one_runtime::run(super::$test());
            })+
        }
    };
}
pub(crate) use on_one_runtime;

pub fn run(test: impl Future<Output = ()>) {
    *running() += 1;
    let _test = Test;
    RUNTIME.block_on(test);
}
