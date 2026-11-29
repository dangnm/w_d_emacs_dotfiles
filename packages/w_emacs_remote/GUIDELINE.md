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

2. Create the key. Skip this step if `$env:USERPROFILE\.ssh\mac_remote_key.pub`
   already exists. Press Enter at each prompt:

   ```powershell
   ssh-keygen -t ed25519 -f $env:USERPROFILE\.ssh\mac_remote_key
   ```

3. Copy the **public** key (`.pub`) from step 2 to the Mac. This asks for the
   Mac's password once. The command sends the file's contents, so the path must
   exist:

   ```powershell
   type $env:USERPROFILE\.ssh\mac_remote_key.pub | ssh <mac-user>@<mac-address> "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"
   ```

4. Test the login with the key. It should not ask for a password. Type `exit`
   to leave:

   ```powershell
   ssh -i $env:USERPROFILE\.ssh\mac_remote_key <mac-user>@<mac-address>
   ```

Running step 3 again adds the same key a second time. That does no harm. If the
Mac's `~/.ssh/authorized_keys` does not contain a line that starts with
`ssh-ed25519`, the key did not arrive. Remove that file on the Mac with
`rm ~/.ssh/authorized_keys` and repeat step 3.

### Let SSH find your key

SSH tries a key by itself only if its name is a standard one, such as
`id_ed25519`. For `mac_remote_key`, tell SSH which key to use in
`%USERPROFILE%\.ssh\config`. This command creates that file as plain text.
Replace `<mac-address>` with the Mac's IP address:

```powershell
[IO.File]::WriteAllText("$env:USERPROFILE\.ssh\config", "Host <mac-address>`n    IdentityFile ~/.ssh/mac_remote_key`n")
```

Check it. The output should include `mac_remote_key`:

```powershell
ssh -G <mac-user>@<mac-address> | findstr /i identityfile
```

If the Mac's IP address changes, change the `Host` line to the new address.

If you name your key `id_ed25519` instead, skip this section.

## 3. Daily use

### Start the server (Mac)

1. Open Emacs on the Mac and press `SPC o t s`.
2. Keep this Emacs open. The server listens only on `127.0.0.1`, port `17853`.

### Connect (Windows)

`SPC o t r c` starts the tunnel through PowerShell, hidden. This is new and is
not yet confirmed on Windows. If it does not connect, start the tunnel yourself,
then connect Emacs to it:

1. In PowerShell, start the tunnel and leave that window open. It shows no
   output when it works:

   ```powershell
   ssh -N -L 17999:127.0.0.1:17853 <mac-user>@<mac-address>
   ```

2. In Emacs on Windows, press `M-x`, type `w-emacs-remote-mirror-open`, press
   Enter, and enter `17999` as the port.
3. To disconnect, click the `remote:` window and press `C-c r d`. Then close
   that window. Closing the PowerShell window also ends the connection.

### Find servers on the LAN

1. On the Mac, the server must be listening (`SPC o t s`). It then advertises
   itself on the LAN.
2. In Emacs on Windows, press `SPC o t r s`. Emacs asks every address of your
   /24 subnet, for about 2 seconds, and lists the servers that answer, with
   their names and addresses.
3. Pick one. Enter your SSH user name if it is not already saved. Then the
   tunnel starts as it does for `SPC o t r c`.

The search is only for /24 subnets (addresses 192.168.x.1 to 192.168.x.254).
On WSL2 it reads the Windows network adapter through PowerShell, since WSL2's
own address is internal. If the search picks the wrong network, set
`w-emacs-remote-discovery-subnet`, for example to `192.168.1.0/24`. Servers on
another subnet or behind a VPN are not found. Use the address with `SPC o t r c`
instead. To hide the Mac from search, set `w-emacs-remote-advertise` to nil on
the Mac.

On Windows the search runs through PowerShell, because Windows Emacs cannot
send the UDP queries itself. Emacs waits about 3 seconds while PowerShell runs.
Windows may ask whether to allow PowerShell to use the network; allow it on
your private network. If the search still fails, its message gives the reason.
You can always use `SPC o t r c` with the Mac's address.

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
| `Permission denied (publickey,password,keyboard-interactive)` | The key is not on the Mac. The usual cause is that step 2.3 sent the wrong text, so `authorized_keys` on the Mac has no `ssh-ed25519` line | On the Mac, run `rm ~/.ssh/authorized_keys`. Then repeat step 2.3 with `mac_remote_key.pub`, and test with step 2.4. If the key works in step 2.4 but Emacs still fails, check the `IdentityFile` line in "Let SSH find your key" |
| `w_emacs_remote: ssh did not open the tunnel within 20 s` after `SPC o t r c` | The tunnel did not start. On Windows, the log is in `w-emacs-remote-ssh.log` in the Emacs config folder | Check that log, then use the tunnel steps in "Connect (Windows)" |
| `Connection refused` or a timeout | The Mac is asleep, the address is wrong, or Remote Login is off | Check the IP address, keep the Mac awake, and check Remote Login |
| `ssh` is not found | The OpenSSH client is not installed | Turn on OpenSSH Client (step 2.1) |
| `port 17853 is in use by another Emacs` | Two servers on one computer | Close one of them |
| `another client took the server` | Only one client connects at a time, and the newest one wins | Reconnect from the client you want to use |
| `disconnected ... Retrying` | The network dropped | Wait. The client retries with longer waits. `C-c r d` stops it |
| SSH warns that the host key changed | The Mac's SSH key changed, for example after a reinstall | Make sure the Mac is yours. Then delete its old line from `~/.ssh/known_hosts` on the client |

## 6. Limits in this version

- Search (`SPC o t r s`) finds servers on /24 subnets only. Typing the address
  (`SPC o t r c`) still works everywhere. The Mac's IP address can change, so
  search again if it does.
- One client at a time.
- The server must be a Mac. Connecting from WSL2 is not supported yet.
- Mouse input is not sent to the server.
- Magit's collapse arrows and right-margin dates are not shown in the client.
- On Windows, `SPC o t r c` starts the tunnel through PowerShell. This is new
  and not yet confirmed; the tunnel steps in "Connect (Windows)" still work.
- A client that stops reading its screen updates is dropped after 15 seconds,
  so it cannot freeze the Mac's Emacs. Queued updates wait for the client's
  acknowledgements.
- While connected, the Mac's Emacs resizes to the Windows window. A maximized
  Mac window is made normal while connected, and maximized again on disconnect.

## 7. Security

- The server listens on `127.0.0.1` only, so the network cannot reach it
  directly.
- The client logs in with an SSH key only. It never asks for a password.
- The saved connections file, `w-emacs-remote-connections.json` in your Emacs
  config folder, stores the host, user, port, and the path to the key file. It
  never stores key contents.
- Turn off Remote Login on the Mac when you are not using this.
- Emacs does not quit by accident during a session. While the Windows client
  is connected, quitting it (`C-x C-c`, closing the last window, `M-x
  kill-emacs`) is refused, and the Mac's Emacs refuses to quit while a client
  is connected. Disconnect (`C-c r d`) or stop the server (`M-x
  w-emacs-remote-server-stop`) first. To allow quitting, set
  `w-emacs-remote-client-protect-quit` or `w-emacs-remote-server-protect-quit`
  to nil.

## 8. Updating

After you pull new changes, reload the config with `SPC h r r`, then restart
the server on the Mac with `SPC o t s`. Restart the client too. The protocol
changed (version 2): a computer running the old version cannot connect to one
running the new version, so update both.
