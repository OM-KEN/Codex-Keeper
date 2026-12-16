# Codex Keeper

[简体中文](README.md)

**Start quota windows on your schedule. Resume tasks when quota resets.**

A small Codex utility in your Mac menu bar:

- **Start the quota timer early:** Start a 5-hour quota window before you use Codex, following your daily schedule, so it is easier to plan around your routine.
- **Resume after quota resets:** When a task pauses because quota runs out, automatically continue it once normal quota recovery is confirmed.
- **Check quota anytime:** See your remaining 5-hour and weekly quota and the next keep-alive or resume time in the menu bar.

## Requirements

An Apple Silicon Mac running macOS 13 or later. Install Codex and sign in with a ChatGPT account first.

This is a beta for local Codex tasks. Scheduled keep-alives require access to `gpt-6-luna`; Keeper does not increase your quota or bypass quota limits.

## Getting started

1. [Download the installer](https://github.com/OM-KEN/Codex-Keeper/releases/latest), drag Codex Keeper to **Applications**, and open it.
2. Set a daily start time and select **Get Started**.

Keep-alive and auto-resume are enabled by default. Click the menu bar icon to view quota, tasks, and settings. Keeper uses your current Codex login to subscribe to quota updates from OpenAI and also watches local changes. While push updates are working, the menu shows the latest reading without a timestamp or an extra request. If push is unavailable, Keeper shows the last update time and normally checks every five minutes. Opening the menu then triggers a check if at least 15 seconds have passed since the last one started. Click Refresh for an immediate check. Turning off Enable Keeper pauses keep-alives, auto-resume, and quota monitoring; turning it back on restores them.

v1.2.0 provides an independent **Enable Keepalive** switch; turning it off keeps quota monitoring and auto-resume available. It also adds a seven-day local token chart in the menu. Click it to view history, output speed, and the API equivalent of recorded usage. Local statistics update hourly or immediately when you click Refresh, and exclude cloud tasks and tasks on other devices.

Keep Keeper running and your Mac awake and online while using it.

## Common questions

<details>
<summary>When does a paused task resume automatically?</summary>

Tasks paused because quota ran out resume once normal recovery is confirmed. If quota returns early, you can choose how Keeper responds in Settings.

- **Ask Me** (default) shows a menu reminder and a notification. Open the task list to choose **Continue now** or **Continue as scheduled**. Without a reply, the task waits for normal recovery.
- **Resume Automatically** tries to resume as soon as Keeper confirms early recovery.
- **Continue as scheduled** waits for the next available scheduled time. If quota was due back at 15:00 and recovery is confirmed at noon, Keeper can resume at 13:00 if that is the next scheduled time.

Automatic continuation respects the five hours before your daily start time. Only **Continue now** overrides that protection. Keeper still checks the account, quota and task before sending.

The switch beside each task controls automatic continuation for this pause. Cancelling in bulk turns those switches off. You can turn a switch back on before quota recovers. When quota recovers, tasks left off disappear from the list. Your conversations in Codex stay intact. A new quota pause starts with the switch on. Turning off auto-resume stops scans for ordinary tasks. Keeper still checks tasks it has already taken over and runs a fresh scan when you re-enable auto-resume.

The timeline shows up to four points. Click a past keep-alive or resume point to see its result. **Quota Reset** marks a confirmed scheduled reset. **Reset Detected** shows when Keeper first confirmed an early reset.

</details>

<details>
<summary>Can I change the message sent when a task resumes?</summary>

Click the task entry in the menu to select tasks and choose a message mode:

- **Use Default Message** sends “Continue” or the custom message you saved in Settings.
- **Use Codex Input** sends the saved draft text without attachments and leaves the draft intact. An empty draft sends “Continue”. If Keeper cannot read the draft, it stops without sending.

Keeper adds a reminder to check the project files and progress before continuing, followed by a blank line. A per-task message saved by an older version stays in effect for this pause unless you change the mode.

The interface supports Simplified Chinese and English and follows the macOS language setting for the app. The default “Continue” follows the language; custom messages stay as written.

</details>

<details>
<summary>What if the app won't open or quota sync fails?</summary>

The disk image is not notarized. If macOS blocks the first launch, verify the download source and follow [Apple's instructions for opening the app](https://support.apple.com/en-us/102445).

If quota sync fails, Keeper retries automatically and keeps the last valid quota with its original update time. Scheduled keep-alives can still be attempted; auto-resume waits for a live confirmation. You can also click the refresh button beside the time. If it keeps failing, check your network, Codex sign-in, and version.

Each scheduled keep-alive has a 10-minute window. Keeper can send one more keep-alive during that time only if the previous request has ended and a subsequent online check confirms that no quota window has opened. An uncertain result blocks a retry. This rule applies only to keep-alives.

If the official Codex CLI cannot be found, click the error message in the menu, enter or choose its executable file, then select **Save and Retry**. Paths with `~/` or spaces are supported. You only need to enter a path if automatic discovery fails.

</details>

<details>
<summary>How do I check for updates or report a problem?</summary>

Click the version number below **Settings…** in the menu to open About. It shows the app icon and version, lets you check for updates, and offers feedback by email or GitHub.

Update Reminders are enabled by default. When a newer version is available, **Update Available** and a green up arrow appear after the version number. Important updates also show a one-time alert. After choosing **Later**, you can still open About and select **View Update on GitHub** to download it. You can turn off reminders in About or check manually at any time.

</details>

## License

This project is open source under the [MIT License](LICENSE). You may use, modify, and distribute it, including for commercial use, provided you retain the copyright and license notice. See the [third-party notices](assets/NOTICE.md) for reused assets.

---

This is an independent project and is not affiliated with OpenAI. Developers can build it using the [development guide](docs/DEVELOPMENT.md), which is currently in Chinese.
