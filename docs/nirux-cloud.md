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

## Disconnect

**Disconnect…** deletes the token from the Keychain and forgets the address. To connect again, you need the token's secret, or a new token.
