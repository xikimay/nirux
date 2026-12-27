# Session pull requests

A session can change branches, work in several repositories and contribute to more than one Product task. Click the product task ("P-14 ›") or the pull request count on the open row, or choose **Session Pull Requests…** from the row menu or command palette. Use ↑ and ↓ to select, Return to open GitHub and Escape to go back. Reading the list leaves the selected workspace, worktree and branch in place.

| Before | After |
| --- | --- |
| ![Current Mac branch with passing checks](../images/session-pulls-before.png) | ![The same session also shows the failed iOS checks and the approval below stays available](../images/session-pulls-after.png) |

![Detail showing the current checkout, a failure known through Product and a merged pull request from session history](../images/session-pulls-detail.png)

The count includes each host, owner, repository and number once. A task section contains its journal and the observations of its linked sessions in this space. **Task only** means this session has no observation or explicit link of its own. **This session** groups the remaining pull requests. A single pull request on the current branch keeps its existing controls.

The first line prioritizes conflicts, failed checks, requested changes and blocked merges. **Last** marks a failed read, an unknown age or evidence older than five minutes. Product ages date the journal event, including the revision for checks. A newer head never inherits earlier checks. The list uses existing reads and takes a snapshot when opened.

To add a missing pull request, paste its full github.com URL and choose **Link**. Nirux checks the returned URL, number, branch and commit with GitHub. **Unlink** removes a manual link from this session. A link doesn't edit Product, start background checks or change which pull request controls Git actions and cleanup.

The screenshots use fictional data. To capture the same 36 rows with and without the summary at 240, 260 and 360 points and the panels for 0, 1, 3 and 8 pull requests, run on a Mac with Xcode.

```sh
export NIRUX_SESSION_PR_CAPTURES="$(mktemp -d)"
scripts/test-app.sh 'SessionPullRequestsTests/testNativeCaptures'
```
