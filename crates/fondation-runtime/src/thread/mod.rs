//! The thread lifecycle moving out of `fondation-remote` (plan task 1.7c), leaf modules first:
//! the initial branch of a new thread ([`branch`]) and the feed ordinals of turn items
//! ([`item_ordinal`]).

pub mod branch;
pub mod child_approvals;
pub mod force_stop;
pub mod item_ordinal;
pub mod links;
pub mod native_child_work;
pub mod no_project;
pub mod overview;
pub mod project_repositories;
pub mod provider_route;
pub mod report;
pub mod requests;
pub mod retry;
pub mod secret_requests;
pub mod task_folder;
pub mod timeline;
pub mod watchdog;
pub mod workspace_folder;
pub mod worktree_gates;
pub mod worktree_layout;
pub mod worktree_migration;
pub mod worktree_repositories;
pub mod worktree_setup;
