# Changelog

## Unreleased

- Added `DashboardDataSource.liveEvents`: `StemDashboardService` now
  subscribes to each queue's broker events (`QueueEvents`) when the broker
  advertises durable broadcast fanout, and `DashboardState` records them in
  the event feed (`source: live`). Requires a broker with
  `supportsDurableBroadcastFanout` (Postgres/Redis); polling is unchanged
  otherwise. Verified by `dashboard_live_events_test` (+2) with
  poll/property suites green.

## 0.2.0

- Raised the minimum Dart SDK to 3.12.0 and the Ormed dependency to 0.3.0.

## 0.1.0

- Updated the dashboard data layer to use Ormed 0.2.0.
- Reworked the dashboard into a richer operations console with dedicated views
  for tasks, jobs, workflows, workers, failures, audit, events, namespaces, and
  search.
- Refactored UI rendering into modular page components and shared table/layout
  primitives for better maintainability.
- Introduced a full Tailwind-based styling system and updated responsive layout
  behavior for sidebar/header/content rendering.
- Improved navigation and Turbo frame behavior to reduce stale-content flashes
  during page switches.
- Expanded dashboard state/service/server models and test coverage to support
  the new views and metadata-rich rendering paths.
- Clarified workflow views by labeling script-runtime nodes as checkpoints
  instead of steps.
- Initial release of the `stem_dashboard` package.
