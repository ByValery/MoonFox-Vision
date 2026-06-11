# Security

MoonFox Vision is designed for use on a trusted local Windows computer.
The web server listens only on `localhost`.

Camera credentials are stored locally in `data/cameras.json` in plain text.
The `data` directory is excluded from Git and must never be committed,
published or attached to an issue.

Before sharing diagnostic information, remove:

- camera IP addresses and RTSP URLs;
- usernames and passwords;
- recording paths containing personal information;
- video recordings and log files.

Do not expose the application port directly to the internet.

