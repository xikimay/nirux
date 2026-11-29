# Nirux Cloud

Nirux Cloud runs tasks on your own nirux-cloud server, so they keep going while your Mac is closed. Nirux reaches the server's API through Cloudflare Access with a service token. With no server set, Nirux sends nothing to any server, and the command palette doesn't list Open Nirux Cloud.

## Connect

1. In Cloudflare Zero Trust, open Access › Service credentials and make a service token. Copy its Client ID and Client Secret: Cloudflare shows the secret only once.
2. In the Access application in front of the server, add a policy with the **Service Auth** action that includes this token.
3. In Nirux, open **Settings › Nirux Cloud**, type the server's address, the Client ID and the Client Secret, then click **Connect**.

Connect saves the address and the token, then asks the server for its list of tasks. The line under the buttons says how many tasks the server has, or why it couldn't list them. For example, "Cloudflare Access asked for a sign-in" means no Service Auth policy lets this token in.

The address must start with `https://`. Plain `http://` is accepted only for a server on your Mac (`localhost`, `127.0.0.1`).

To replace the token, type the new Client ID and Client Secret and click Connect again. To use another address with the same token, change the address and leave the token fields empty: the token moves to the new address.

## What leaves your Mac

- The Client ID and the Client Secret stay in your login Keychain, under "Nirux Cloud service token". Nirux never writes them to its settings, its logs, or an agent's environment. The fields never show them again; empty, Connect keeps the saved ones.
- They go only to the server you set, with each request. Nirux doesn't follow redirects, so a token that Access refuses never reaches Access's sign-in page. It keeps no cookie or cache from an earlier answer either: each request gets in on its own token.
- Connecting sends one request, for the list of tasks. Nothing else is sent.

## The server's page

**Open Nirux Cloud**, in Settings › Nirux Cloud or in the command palette (`Cmd+P`), shows the server's page in a browser column of the current task. You sign in there through Cloudflare Access, as in any browser. The command palette lists the action only once a server is set.

## Send Online and Resume Here

Once a server is set, the menu of a task whose worker is Claude Code (right-click its row, or **⋯**) offers **Send Online…**. The task then runs on the server, and you can close your Mac. **Resume Here** brings it back. Only one copy of a task runs at a time: Claude stops here before the server takes the task, and starts here again only after the server gives the conversation back.

Send Online first checks that the server answers. It then asks before anything leaves your Mac, and names what goes where:

- **Code, for a task in a repository:** the commits not yet on `origin`, plus every change that git doesn't ignore as one more commit, pushed to `origin` on a hidden branch `nirux/online/<task>`. Anyone who can read that repository can read this branch, and workflows that run on any push start for it. Your branch, index and files stay as they are, and what git ignores (`.env`, build output, credentials) never leaves. `origin` must be on GitHub or use https, so the server can clone it.
- **Files, for a task without a repository:** the task's folder, as an archive sent to the server. What a `.gitignore` in the folder leaves out (and your own git excludes) stays on the Mac, as for a repository. The confirmation gives the archive's size.
- **Conversation:** the Claude conversation, and Claude's memory notes for the project, sent to the server.

Claude must be waiting at its prompt with nothing typed, otherwise Send Online says so and does nothing. A folder's archive can't exceed 24 MB, because the server takes at most 32 MiB of it in base64. The archive, the conversation and the notes together, as sent, can't exceed 90 MB, because Cloudflare accepts at most 100 MB in one request (Free and Pro plans). Past either limit, Send Online refuses before anything leaves your Mac, says the size and the limit, and the task stays here. GitHub refuses any file over 100 MB in a push: the push then fails, and the task runs here again.

If the server refuses the import, Nirux restarts the original Claude conversation here. If the reply is lost, the row can show **Awaiting cloud reply**. Choose **Resume Here** to check again, including after reopening Nirux. Claude stays stopped until Nirux can identify the imported session and confirm ownership. While the server owns the task, its row says **Online on Nirux Cloud**.

For repository tasks, commit or unstage staged changes before sending. Keep the worktree on its original branch while the task is online. Your uncommitted changes come back as a commit named "Nirux Cloud: the work in progress as the task went online", under the commits made online. Memory notes come back only where they changed online. If a note also changed here meanwhile, yours stays, and the server's copy is written beside it with `.from-nirux-cloud` added to its name.

Resume Here asks the server for the task back, and the row says "Coming back…" while its Claude stops there. Nirux checks the returned session and prepares its files. It brings the code back into the original branch or folder, installs the conversation and notes, and restarts Claude in the terminal that sent it. If the branch, index or worktree changed here, put your changes aside and switch back to the original branch before trying again. If a restore is interrupted, use **Resume Here** to finish it. **Resume Here to restart** means the Mac owns the task and the original terminal still needs to restart. Files included in the snapshot and deleted online are removed here too. Once the returned files are installed, Claude can restart even if origin is offline. Nirux keeps the hidden branch and its expected commit in a cleanup list and retries deletion in the background. A branch that someone moved to another commit is preserved.

## Disconnect

**Disconnect…** deletes the token from the Keychain and forgets the address. While tasks are online on that server, it refuses: bring them back first. A task online can't be closed either. To connect again, you need the token's secret, or a new token.
