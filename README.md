# email-emacs

An Emacs email client that feels like editing text. A port of [email-nvim](https://github.com/zachpodbielniak/email-nvim) to Emacs Lisp for Doom Emacs / Evil mode.

Read, compose, reply, forward, search, and delete emails — all with Vim motions and `:w`.

Built on [email.c](https://github.com/zachpodbielniak/email.c) for IMAP/SMTP via libetpan.

## Features

- **Inbox as a buffer** — navigate messages with `j`/`k`, open with `RET`, go back with `DEL`
- **Delete by removing lines** — `dd` lines from the inbox, `:w` to delete those emails from the server
- **Compose with headers** — `To:`, `Cc:`, `Bcc:`, `Subject:` parsed from the buffer; `:w` to send
- **CSV and semicolon addresses** — `To: alice@x.com, bob@y.com; carol@z.com` just works
- **Reply quoting** — `r` quotes the message with `>` prefixes; `R` for reply-all
- **Forward** — `f` inserts a forwarded message header block
- **Folder navigation** — `DEL` from inbox opens folder list; `RET` to enter a folder
- **Search** — `/` in inbox or `:EmailSearch query`
- **Configurable signature** — auto-inserted below the `-- ` line in compose
- **Async operations** — all email.c calls are non-blocking via `make-process`
- **Evil Ex commands** — `:Email`, `:EmailCompose`, `:EmailFolders`, `:EmailSearch`, `:EmailHelp`
- **Doom keybindings** — `SPC m m/c/f/s`

## Requirements

- Emacs 29+
- [Doom Emacs](https://github.com/doomemacs/doomemacs) with Evil mode (`:email` module NOT required)
- `email.c` CLI tool (compiled and in `$PATH` or set via `email-cmd`)

## Installation

### Option 1: Direct load (simplest, matches vimban.el / shell-runner.el pattern)

Add to `~/.config/doom/config.el`:

```elisp
(load! "/path/to/email-emacs/email-emacs.el")
```

Then configure:

```elisp
(after! email-emacs
  (setq email-cmd          "email.c"
        email-from         "you@example.com"
        email-signature    "Your Name\nhttps://example.com"
        email-confirm-send t))
```

### Option 2: Doom package (cleaner)

Add to `~/.config/doom/packages.el`:

```elisp
(package! email-emacs
  :recipe (:local-dir "/path/to/email-emacs"))
```

Add to `~/.config/doom/config.el`:

```elisp
(use-package! email-emacs
  :commands (email-open email-compose email-folders email-search email-help)
  :config
  (setq email-cmd          "email.c"
        email-from         "you@example.com"
        email-signature    "Your Name"
        email-confirm-send t))
```

## Configuration

All options are plain `defvar` variables — set them with `setq`.

| Variable | Default | Description |
|----------|---------|-------------|
| `email-cmd` | `"email.c"` | Path or name of the email.c binary |
| `email-config-file` | `nil` | Path to email.yaml (nil = auto-detect) |
| `email-from` | `nil` | Your email address (used for reply-all filtering) |
| `email-signature` | `nil` | Signature text appended below `-- ` in compose |
| `email-default-folder` | `"INBOX"` | Folder opened by `:Email` with no argument |
| `email-inbox-limit` | `50` | Max messages fetched per folder |
| `email-auto-mark-read` | `nil` | Mark as `\Seen` when opened in the reader |
| `email-confirm-delete` | `t` | Prompt before committing deletions on `:w` |
| `email-confirm-send` | `t` | Prompt with recipient list before sending on `:w` |
| `email-converters` | see below | MIME content-type → shell command alist |

### Content Converters

`email-converters` maps MIME content-type regexps to shell commands. When the reader opens
a message whose `Content-Type` matches a key, the raw body is piped through the command.

`%{charset}` in the command string is replaced with the message's charset (defaults to `utf-8`).

Default: `text/html` is converted via `w3m -dump` so HTML emails render as readable plain text.

```elisp
(setq email-converters
      '(("text/html"       . "w3m -dump -o display_link_number=1 -T text/html -I %{charset} -O utf-8")
        ("text/rtf"        . "unrtf --text")
        ("application/pdf" . "pdftotext -layout - -")))
```

## Usage

### Ex Commands

| Command | Description |
|---------|-------------|
| `:Email [folder]` | Open inbox (default: INBOX) |
| `:EmailCompose` | Compose a new email |
| `:EmailFolders` | List IMAP folders |
| `:EmailSearch [query]` | Search emails by subject |
| `:EmailHelp` | Show keybind and config reference |

### Doom Keybindings

| Key | Action |
|-----|--------|
| `SPC m m` | Open inbox |
| `SPC m c` | Compose new email |
| `SPC m f` | Open folder list |
| `SPC m s` | Search emails |

### Inbox

| Key | Action |
|-----|--------|
| `RET` | Open email under cursor |
| `DEL` | Open folder list |
| `r` | Reply to email under cursor |
| `f` | Forward email under cursor |
| `c` | Compose new email |
| `m` | Move email to another folder |
| `s` | Star/flag email |
| `gr` | Refresh inbox |
| `/` | Search emails |
| `dd` | Delete line (mark message for deletion) |
| `:w` | Commit pending deletions to server |
| `q` | Close buffer |

**Deleting emails:** Remove lines from the inbox buffer with `dd` (or visual select + `d`),
then `:w` to delete those messages from the server. The deletion is confirmed if
`email-confirm-delete` is `t`.

### Reader

| Key | Action |
|-----|--------|
| `DEL` | Back to inbox |
| `r` | Reply |
| `R` | Reply all |
| `f` | Forward |
| `c` | Compose new email |
| `q` | Close buffer |

### Compose

The compose buffer has a plain-text header section:

```
To: alice@example.com, bob@example.com
Cc: carol@example.com
Bcc:
Subject: Meeting notes
────────────────────────────────────────────────────────────────────────

Body text here...

> Quoted reply text

--
Your signature
```

Edit headers and body with normal Vim motions. `:w` or `C-c C-c` sends. `C-c C-k` discards.

Addresses can be comma- or semicolon-separated. Indented continuation lines are supported.

### Folder List

| Key | Action |
|-----|--------|
| `RET` | Open folder in inbox |
| `gr` | Refresh list |
| `q` | Close buffer |

## Faces

| Face | Default Link | Purpose |
|------|-------------|---------|
| `email-header-face` | `font-lock-keyword-face` (bold) | Header field names |
| `email-separator-face` | `font-lock-comment-face` | ─── separator line |
| `email-unread-face` | `font-lock-string-face` (bold) | Unread inbox lines |

Override in your config:

```elisp
(custom-set-faces
 '(email-unread-face ((t :foreground "#cba6f7" :weight bold))))
```

## License

AGPLv3 — see [LICENSE](LICENSE)
