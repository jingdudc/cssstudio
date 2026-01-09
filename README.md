# CSS Studio Installer (Community Edition)

This repository provides a **one-click installer** for deploying a community demo system inspired by the CSS Studio platform.

It is designed for:
- Learning and exploration
- Local or self-hosted demos
- Community experimentation
- Understanding system architecture and visual design concepts

This repository does **NOT** contain the production system used by CSS Studio LLC.

---

## 🎯 What This Is (and Is Not)

### What this repository IS
- A safe, reproducible demo installer
- A reference system for Glass UI–inspired design
- An example of deployment structure and operational discipline
- A starting point for community customization

### What this repository is NOT
- The official CSS Studio production system
- A hosted service
- A drop-in replacement for enterprise deployments
- A source of production secrets or internal infrastructure

---

## 🚀 Quick Start (One-Click Demo)

### Requirements
- Docker
- Docker Compose

### Install & Run

```bash
git clone https://github.com/jingdudc/cssstudio-installer.git
cd cssstudio-installer
cp .env.example .env
docker compose up -d

Then open your browser:
http://localhost:8080
🧪 Demo Mode (Default)

This installer runs in Demo Mode by default.

Demo Mode characteristics:
	•	No real OAuth providers
	•	No payment systems
	•	No production secrets
	•	No destructive admin actions
	•	Safe local defaults

The goal is to be secure-by-default and easy to explore.

⸻

🧱 Architecture Overview

This installer follows a minimal, transparent architecture:
	•	Containerized services (Docker)
	•	Clear separation of code and configuration
	•	Environment-based configuration
	•	No hidden automation or privileged system changes

All configuration is explicit and auditable.
🔧 Configuration

Configuration is handled via environment variables.

Example (.env.example):
NODE_ENV=demo
APP_NAME=CSS Studio Community Demo
PORT=8080
Rules:
	•	.env files are never committed
	•	No secrets are included in this repository
	•	Users are responsible for securing their own environments
Rules:
	•	.env files are never committed
	•	No secrets are included in this repository
	•	Users are responsible for securing their own environments

🔐 Security Notice

This repository intentionally excludes:
	•	Production credentials
	•	Internal deployment scripts
	•	Infrastructure automation used by CSS Studio LLC

If you plan to use this system beyond local demos:
	•	You must perform your own security hardening
	•	You are responsible for secrets management
	•	You should review network exposure, TLS, and access controls

See: SECURITY.md
🧠 Stability & Operations

Operational principles:
	•	Reproducible deployments
	•	Easy teardown and restart
	•	Clear failure modes
	•	No irreversible actions by default

This system favors recoverability over complexity.
🎮 Visual System Philosophy

The demo system reflects core CSS Studio ideas:
	•	Glass-style UI as a system-level concept
	•	Calm, controlled motion
	•	Parameterized visual behavior
	•	Visual fidelity balanced with performance

Visual design is treated as architecture, not decoration.
📄 License

This project is open-source under the terms described in LICENSE.
™ Trademark Notice

The name CSS Studio, associated logos, and branding are trademarks of CSS Studio LLC.

This repository provides code only.

You may NOT:
	•	Present your project as the official CSS Studio
	•	Use the CSS Studio name or logo for commercial offerings
	•	Imply endorsement by CSS Studio LLC

See: TRADEMARK.md
🤝 Community & Contributions

Contributions are welcome in the spirit of:
	•	Learning
	•	Exploration
	•	Respectful experimentation

This repository is provided as-is, without commercial support obligations.
🌱 Closing Note

This installer represents the belief that:
	•	Systems should be understandable
	•	Deployment should be humane
	•	Visual design deserves architectural rigor
	•	Open sharing and clear boundaries can coexist
