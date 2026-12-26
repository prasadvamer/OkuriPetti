# OkuriPetti

<div align="center">
  <img src="assets/logo/cover-globe.png" alt="OkuriPetti cover" width="640">
</div>

The name is Japanese 送り (okuri, sending) and Malayalam പെട്ടി (petti, box).

A little box for sending files to the people you love, however far away. Drop a file or a link into Telegram, pick their device, and OkuriPetti delivers it straight there over Tailscale. Made for a few people, close at heart.

Files can be larger than 3 GB. A link must be an HTTP(S) download link, see [Links](#links).

## Setup

Only Docker is needed. Ruby and the gems live inside the container.

1. Talk to [@BotFather](https://t.me/BotFather), send `/newbot` and copy the token. Use a new bot, not one that another program already uses.
2. Open [my.telegram.org](https://my.telegram.org), go to "API development tools", create an app and copy `api_id` and `api_hash`.
3. Create the two settings files and fill them in, see [Devices](#devices) for the second:

   ```bash
   cp .env.example .env
   ```

   ```bash
   cp devices.example.yaml devices.yaml
   ```

4. Start:

   ```bash
   docker compose up --build
   ```

5. Log in to Tailscale, see below.

Then send the bot a file or a link. The download starts at once, and the same message shows the progress and asks for the device. You can tap a device while it waits or downloads, or not at all. After the tap, one message with the queue shows all transfers with their speed and the time that is left, the same as `/status`. It stays until nothing is left, and the result of each file comes in a short message of its own:

- Each file shows whether it is downloading or being sent, or waits to download or to be sent, and what it waits for.
- Files for different devices are downloaded and sent at the same time, up to three. The next one waits until one of them has ended.
- Files for the same device go one after the other, in the order in which they came.
- As long as you have not tapped a device, a file waits only for your other files without a device. After the tap it waits only for that device.
- Without a device, the bot keeps the file and goes on with the next one. The question goes away, and `/files` sends the file.
- The same Telegram file for two devices is downloaded one after the other. It is faster to send it once, and then again from `/files`.
- A file from `/files` does not wait for a download, and does not count for the three.

The queue is lost when the bot restarts.

The chat stays clean. Your message is deleted as soon as the job has ended, in whatever way, and a command as soon as it is answered. The bot's message follows some seconds later. The times, and the gaps in the `/devices` list, are in `settings.yaml`. A change there works at once. The log keeps the errors.

All texts, icons and buttons of the bot are in `message_formats.yml`, with a sample of each one and when it is shown. A change there works at once too. When it has a mistake, the bot goes on with the old text and the log tells what is wrong.

| Command | What it does |
| --- | --- |
| `/files` | Shows the files that are still on the home machine. Tap one to send it to a device, without a new download, or to delete it. Then the list comes back. Unfinished downloads from Telegram are below the list, with one button that deletes them all. |
| `/status` | Shows what is running and waiting, and the free space on the home machine, and stays current until nothing is left. A chat has only one such message, so the older one goes away. Those that you may cancel have a cancel button, which asks before it stops anything and then shows the list again. A file that was already downloaded completely stays in `/files`. |
| `/devices` | Shows the connected devices and their status. |
| `/retry` | Tries your last failed one again, after a failed delivery without a new download. Forgotten when the bot restarts, but the file is still in `/files`. |

The Telegram server cannot stop a download. After a cancel it goes on in the background and uses the connection, and then the bot deletes the file. Until then `/status` shows it below the queue, and the check of the free space counts what is still to come. After a restart the bot does not know these downloads any more. What is left of them is in `/files` as an unfinished download as soon as it has not changed for ten minutes and no running download can be using it. The server does not tell which files it uses. So when only the bot was restarted, the space can come back later than the delete. A download from a link stops at once.

### Links

The link must lead to the file itself, not to a page with a download button, and must work without a login. When the connection is lost, the bot continues where it stopped if the server allows that.

## Tailscale login

Tailscale runs in its own container and joins your network as `okuripetti`. Nothing is installed on the home machine. While the bot is running, do this once:

```bash
docker compose exec tailscale tailscale up --hostname=okuripetti
```

Open the link that it prints and log in with the same Tailscale account as the devices that will receive files. The login stays in the Docker volume `okuripetti_ts-state`.

- In the [admin console](https://login.tailscale.com/admin/settings/general), turn on **Send Files**.
- On the [Machines page](https://login.tailscale.com/admin/machines), open the menu of `okuripetti` and choose **Disable key expiry**. Otherwise the login ends after some months.

## Run production on your computer

`compose.prod.yml` runs a second OkuriPetti next to the local one. The two share nothing.

Put the production values in `.env.prod`, with the same names as in `.env`, and the devices in `devices.prod.yaml`. Git ignores both, and they are never copied into the image. The code is inside the image, so an edit changes nothing until you build again.

```bash
# Start or update
docker compose -f compose.prod.yml up -d --build

# Log in to Tailscale, once
docker compose -f compose.prod.yml exec tailscale tailscale up --hostname=prod-okuripetti

# Log of the bot
docker compose -f compose.prod.yml logs -f bot

# Stop and remove
docker compose -f compose.prod.yml down -v
```

- Use another Telegram bot than the local one, with its own token. Two programs cannot use the same token.
- The downloads and the Tailscale login are in one Docker volume, `prod-okuripetti`. `down` keeps it, `down -v` deletes it.
- After a change in the code, `.env.prod`, `settings.yaml` or `message_formats.yml`, run the start command again.
- After a change in `devices.prod.yaml`, run `docker compose -f compose.prod.yml up -d --force-recreate bot`. Without it, the bot may keep the old devices.
- Turn off the key expiry of `prod-okuripetti` too, as described above.

## Devices

Each device in `devices.yaml` becomes a button. `tailscale_name` is the name on the Machines page. `owner` is optional: `/devices` and the buttons show the devices of one owner together, below the name of the owner. A change works at once.

Everybody in `ALLOWED_USER_IDS` sees all files and the whole queue, and can delete kept files. But only the sender of a file and the owner of its device can cancel it. For that, the bot must know the Telegram user id of each owner, the same number as in `ALLOWED_USER_IDS`:

```yaml
owners:
  Anu: 123456789
```

The name must be the same as `owner` of the devices. Without the id, only the sender can cancel. A new id counts for files whose device is chosen after the change.

### Linux laptop

Received files wait in Tailscale's inbox until something saves them. This service saves them to `~/OkuriPetti`. Run on the laptop, with `device-scripts/okuripetti-receive.service` copied to it:

```bash
sudo tailscale set --operator=$USER
```

```bash
install -D -m 644 okuripetti-receive.service ~/.config/systemd/user/okuripetti-receive.service
```

```bash
systemctl --user enable --now okuripetti-receive
```

For another folder or a pen drive, change `%h/OkuriPetti` in the file.

### Windows and macOS

Nothing to set up. Files arrive in Downloads.

## Downloaded files

They are in `data/staging`, each in its own folder. The bot deletes a file some hours after its last delivery, or after its download when it was never delivered. Both times are in `settings.yaml`, and `/files` shows how long each file still stays.

The rest of `data` belongs to the Bot API server. One folder there has the bot token in its name, so do not share `data`. Git and the Docker build ignore it.

## Tests

```bash
docker compose run --rm --no-deps bot ruby test/all_test.rb
```
