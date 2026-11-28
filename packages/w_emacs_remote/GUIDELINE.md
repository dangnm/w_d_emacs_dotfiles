# w_emacs_remote guideline

w_emacs_remote shows a GUI Emacs that runs on a Mac (the **server**) inside a
GUI Emacs on another computer (the **client**). The client sends your keys to
the server, and the server's screen is drawn in the client. The connection runs
over SSH.

This is a test build. The design is in `architecture.txt` in this folder.

## What you need

- **Server:** a Mac with GUI Emacs and this config. Start Emacs from the Dock or
  the Finder, not with `emacs -nw`. The server needs a real window.
- **Client:** a GUI Emacs with this config, on Windows or another Mac.
- Both computers on the same network, or the server reachable by its IP address.
- An OpenSSH client on the client computer. Windows 10 and 11 include it.

In this guide, `<mac-user>` is the Mac's login name, and `<mac-address>` is the
Mac's IP address on the network.

## 1. Mac (server), one time

1. Turn on **System Settings > General > Sharing > Remote Login**. Allow access
   for your own account.
2. Find the two values you need:
   - Login name: run `whoami` in Terminal.
   - IP address: run `ipconfig getifaddr en0` in Terminal, or look under
     **System Settings > Wi-Fi > Details**.

## 2. Windows (client), one time: SSH key

Use PowerShell for these steps.

1. Check that the OpenSSH client is installed:

   ```powershell
   ssh -V
   ```

   If it is missing, turn it on under **Settings > System > Optional features >
   Add a feature > OpenSSH Client**.

2. Create a key. Skip this step if `$env:USERPROFILE\.ssh\id_ed25519.pub`
   already exists. Press Enter at each prompt:

   ```powershell
   ssh-keygen -t ed25519
   ```

3. Copy the public key to the Mac. This asks for the Mac's password once:

   ```powershell
   type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <mac-user>@<mac-address> "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"
   ```

4. Test the login. It should not ask for a password. Type `exit` to leave:

   ```powershell
   ssh <mac-user>@<mac-address>
   ```

Running step 3 again adds the same key a second time. That does no harm.

## 3. Daily use

### Start the server (Mac)

1. Open Emacs on the Mac and press `SPC o t s`.
2. Keep this Emacs open. The server listens only on `127.0.0.1`, port `17853`.

### Connect (Windows)

1. Press `SPC o t r c`. Emacs waits while it connects, for up to 20 seconds.
2. At **SSH host**, type the Mac's IP address.
3. At **SSH user**, type the Mac's login name. The default is your Windows
   login name, so change it.
4. Later, pick a saved connection from the list. `RET` uses the last host.

### Keys in the client

- Every key you press goes to the server.
- `C-c r s` shows the connection status.
- `C-c r d` disconnects.

### Disconnect and forget

- `SPC o t r d` disconnects.
- `SPC o t r f` forgets a saved connection.
- When no client is connected, the server gets back its own window size.

## 4. Test on one computer (no SSH)

1. In one Emacs, press `SPC o t s`.
2. In a second Emacs on the same computer, press `SPC o t c`.

`SPC o t c` reaches only a server on the same computer. From another computer
it fails. Use `SPC o t r c` for another computer.

## 5. Troubleshooting

| What you see | Likely cause | What to do |
|---|---|---|
| `no server on this computer, 127.0.0.1:17853` | `SPC o t c` was used on a computer with no server | Use `SPC o t r c`, and start the server on the Mac with `SPC o t s` |
| `Permission denied (publickey)` | The key is not on the Mac, or Remote Login is off | Repeat step 2.3, and check Remote Login on the Mac |
| `Connection refused` or a timeout | The Mac is asleep, the address is wrong, or Remote Login is off | Check the IP address, keep the Mac awake, and check Remote Login |
| `ssh` is not found | The OpenSSH client is not installed | Turn on OpenSSH Client (step 2.1) |
| `port 17853 is in use by another Emacs` | Two servers on one computer | Close one of them |
| `another client took the server` | Only one client connects at a time, and the newest one wins | Reconnect from the client you want to use |
| `disconnected ... Retrying` | The network dropped | Wait. The client retries with longer waits. `C-c r d` stops it |
| SSH warns that the host key changed | The Mac's SSH key changed, for example after a reinstall | Make sure the Mac is yours. Then delete its old line from `~/.ssh/known_hosts` on the client |

## 6. Limits in this version

- Finding servers on the LAN is not built. Type the address each time. The
  Mac's IP address can change.
- One client at a time.
- The server must be a Mac. Connecting from WSL2 is not supported yet.
- Mouse input is not sent to the server.
- Magit's collapse arrows and right-margin dates are not shown in the client.
- Connecting blocks Emacs for up to 20 seconds.

## 7. Security

- The server listens on `127.0.0.1` only, so the network cannot reach it
  directly.
- The client logs in with an SSH key only. It never asks for a password.
- The saved connections file, `w-emacs-remote-connections.json` in your Emacs
  config folder, stores the host, user, port, and the path to the key file. It
  never stores key contents.
- Turn off Remote Login on the Mac when you are not using this.

## 8. Updating

After you pull new changes, reload the config with `SPC h r r`, then restart
the server on the Mac with `SPC o t s`. Restart the client too.
