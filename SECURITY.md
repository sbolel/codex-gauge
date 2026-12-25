# Security Policy

## Overview

Codex Gauge is an independent, locally run macOS menu bar app maintained by Sinan Bolel. It reads subscription quota and reset-credit information through the installed, signed-in Codex CLI and can redeem an already-available reset credit only after a deliberate selection and approval. It is not affiliated with or endorsed by OpenAI.

Security reports concerning this repository and its local app are welcome. For vulnerabilities in Codex, ChatGPT, or OpenAI's services themselves, report them through [OpenAI's vulnerability disclosure program](https://openai.com/policies/coordinated-vulnerability-disclosure-policy/), rather than through this project.

## Supported Use

Use Codex Gauge from a single trusted macOS login. Anyone with access to your unlocked session can initiate an authentication request. Use separate logins on shared Macs and lock the screen when leaving your Mac. The device-owner check controls actions in Codex Gauge. The signed-in ChatGPT app and Codex CLI can act independently, and a person with local configuration access can change the app's preferences directly.

## Supported Versions

The latest released version is the primary supported version. Until tagged releases are available, reports should identify the relevant commit on `main`. Older versions are handled on a best-effort basis.

## Security Vulnerability Reporting

Please do **not** publish suspected vulnerabilities in public GitHub issues, pull requests, or discussions.

- Use this repository's **Security → Report a vulnerability** option if private vulnerability reporting is enabled.
- Otherwise, use the contact options at [sinanbolel.com](https://sinanbolel.com) to arrange a private reporting channel before sharing sensitive details.

Include the affected version or commit, macOS and Codex CLI versions, a description of the potential impact, steps to reproduce, and sanitized supporting evidence. Never include API keys, session tokens, account or credit identifiers, or raw signed-in account responses. Do not consume a real reset credit, test with someone else's account, or disrupt other users to demonstrate a vulnerability.

## Security Boundaries

The app's trust boundary includes the local process, the installed Codex CLI, the JSON-RPC stdio transport, the account-reported response, and the explicit user interaction that authorizes a reset. Relevant security properties include:

- Refresh and `--check` must remain read-only. They must never redeem credits, start an agent turn, purchase anything, or change account settings.
- A redemption requires a deliberate choice of one available credit followed by fresh macOS device-owner authentication. Codex Gauge delegates authentication entirely to macOS and saves only the enabled preference. Failed, canceled or unavailable authentication blocks submission.
- Turning authentication off requires its own device-owner approval. Re-enabling takes effect immediately. While authentication is off, redemption requires a continuous 1.5-second hold or a separate deliberate confirmation using the keyboard and VoiceOver alternative. Retry follows the same rule as first use.
- Immediately before submitting, re-read and verify the current account, exact credit ID, availability and expiration on the same connection.
- Use an idempotency key for each logical reset attempt; never retry a mutation automatically. Preserve the same key for a deliberate retry of an uncertain attempt.
- Do not directly access, extract, persist, or log Codex authentication credentials. Do not persist raw account responses, account or credit IDs, or personal account information. Keep process output bounded and time-limited, and terminate only processes started by this app.
- Treat missing or malformed data and ambiguous operation results as unknown; never display fabricated quota or successful redemption.
- Keep the app free of unsolicited telemetry and unnecessary permissions. Do not broaden its access to the user’s filesystem, browser, or other applications without a specific, reviewed reason.

Possible vulnerabilities include unauthorized, accidental, duplicate, or cross-account reset redemption; disclosure of credentials or account data; unsafe command execution; and unbounded subprocess or response processing. This list is not exhaustive.

## Security Vulnerability Response

The maintainer will aim to acknowledge reports within five business days, investigate in good faith, and keep the reporter informed during triage and remediation when possible. This is a best-effort commitment for an independently maintained project, not a service-level guarantee.

Information shared privately will be handled on a need-to-know basis. Please coordinate disclosure so that users have an opportunity to apply a fix. Reporter credit will be included where requested and appropriate.

## Disclosures

Coordinated vulnerability disclosures will use [GitHub Security Advisories](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing/about-coordinated-disclosure-of-security-vulnerabilities) when appropriate. A disclosure should identify the affected versions, impact, available fix, and any verified workaround, after a fix is available when practical.

## Attributions

Adapted from the security policy in Sinan Bolel's personal website repository, which draws inspiration from [GitHub](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing/about-coordinated-disclosure-of-security-vulnerabilities), [HashiCorp](https://www.terraform.io/security), [Helm](https://github.com/helm/community/blob/main/SECURITY.md), and [Kubernetes](https://github.com/kubernetes/community/blob/master/SECURITY.md).
