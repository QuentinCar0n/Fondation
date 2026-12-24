//! The git, pull request and issue pages of a computer: what the views of the Mac app decide by
//! themselves (`GitActions.swift`, `ActivityPages.swift`, `PullRequest*.swift`,
//! `IssueDetailPage.swift`). The rules shared with the phone stay in `phone`.

mod code;
mod detail;
mod lists;
mod repo;
mod work;

pub use code::*;
pub use detail::*;
pub use lists::*;
pub use repo::*;
pub use work::*;
