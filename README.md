# ShopLite on AWS: 3-Tier Deployment, Manual and Containerized

A small 3-tier web application (React frontend, Node.js API, MariaDB database) deployed on AWS twice:

1. **Manually** on three EC2 instances inside a custom VPC, to understand each tier, its network rules and its failure modes.
2. **With Docker Compose** on a single EC2 instance, so the whole stack starts with one command and runs the same on a laptop and on AWS.

**Demo video:** [ADD YOUR VIDEO LINK HERE]

![ShopLite running on EC2](docs/screenshots/app-running.png)

> **Credit:** the ShopLite application code comes from [awsdevop183/shoplite](https://github.com/awsdevop183/shoplite), a teaching project for EC2 deployment. This repository is my fork. My work is the cloud side: network design, security groups, server setup, containerization (Dockerfiles and Compose), and this documentation. The original README is kept in `docs/ORIGINAL-README.md`.

---

## Contents

- [ShopLite on AWS: 3-Tier Deployment, Manual and Containerized](#shoplite-on-aws-3-tier-deployment-manual-and-containerized)
  - [Contents](#contents)
  - [Architecture](#architecture)
    - [Manual deployment (three servers)](#manual-deployment-three-servers)
    - [Docker deployment (one server)](#docker-deployment-one-server)
  - [Part 1: Manual deployment on three EC2 instances](#part-1-manual-deployment-on-three-ec2-instances)
    - [Network and security groups](#network-and-security-groups)
    - [Build order: database, then backend, then frontend](#build-order-database-then-backend-then-frontend)
  - [Part 2: Docker and Docker Compose](#part-2-docker-and-docker-compose)
    - [What was added](#what-was-added)
  - [Deploy the Docker version on EC2](#deploy-the-docker-version-on-ec2)
  - [Security design](#security-design)
  - [Problems I ran into and how I fixed them](#problems-i-ran-into-and-how-i-fixed-them)
  - [What I would change for production](#what-i-would-change-for-production)
  - [Cost notes](#cost-notes)
  - [License and credit](#license-and-credit)

---

## Architecture

The same three tiers in both deployments:

| Tier | Software | Port | Who may connect |
|---|---|---|---|
| Frontend | Nginx serving the built React app, and proxying `/api` | 80 | The internet |
| Backend | Node.js / Express API | 5000 | Only the frontend |
| Database | MariaDB (MySQL-compatible) | 3306 | Only the backend |

The browser talks only to the frontend. Nginx forwards every `/api/...` request over the private network to the backend, and the backend queries the database. The backend and the database are never exposed directly.

### Manual deployment (three servers)

```
                 Internet
                    |  HTTP 80
        +-----------v-----------+   VPC 10.0.0.0/16 (ap-south-1)
        |  shoplite-frontend    |   sg-frontend: 80 from anywhere, 22 from my IP
        |  Nginx + React files  |
        +-----------+-----------+
                    |  5000 (private IP)
        +-----------v-----------+   sg-backend: 5000 from sg-frontend only
        |  shoplite-backend     |
        |  Node.js (systemd)    |
        +-----------+-----------+
                    |  3306 (private IP)
        +-----------v-----------+   sg-db: 3306 from sg-backend only
        |  shoplite-db          |
        |  MariaDB              |
        +-----------------------+
```

### Docker deployment (one server)

```
                 Internet
                    |  HTTP 80
        +-----------v-----------------------------------------------+
        |  EC2 instance (public subnet) running Docker              |
        |                                                           |
        |  [frontend: Nginx] --> [backend: Node] --> [db: MariaDB]  |
        |        Docker network (only port 80 is published)         |
        |                                      volume: db_data      |
        +-----------------------------------------------------------+
```

![VPC resource map](docs/screenshots/vpc-resource-map.png)

---

## Part 1: Manual deployment on three EC2 instances

**Environment:** AWS region ap-south-1 (Mumbai), custom VPC `10.0.0.0/16`, Amazon Linux 2023, `t3.micro` instances, one key pair.

### Network and security groups

Security groups reference each other instead of IP ranges, so each tier trusts only the tier in front of it.

| Security group | Inbound rules |
|---|---|
| `sg-frontend` | HTTP 80 from `0.0.0.0/0`; SSH 22 from my IP |
| `sg-backend` | TCP 5000 from `sg-frontend`; SSH 22 from my IP |
| `sg-db` | TCP 3306 from `sg-backend`; SSH 22 from my IP |

All three instances were placed in a public subnet with public IPs so I could install packages and SSH in. Access between tiers is still restricted by the security groups above. (A production setup would put the backend and database in private subnets, see below.)

![Security group rules](docs/screenshots/security-groups.png)

### Build order: database, then backend, then frontend

Each tier needs the one behind it to exist and be reachable, so I built and tested them in that order.

**1. Database server**

```bash
sudo dnf install -y mariadb105-server git
sudo systemctl enable --now mariadb
sudo mysql < database/schema.sql          # creates the shoplite database and sample data
sudo mysql < database/create-user.sql     # creates the application user
sudo ss -tlnp | grep 3306                 # confirm it listens on the network
```

**2. Backend server**

```bash
sudo dnf install -y git nodejs npm mariadb105
mysql -h <db-private-ip> -u shopuser -p -e "SELECT COUNT(*) FROM shoplite.products;"   # connectivity test first
sudo cp -r shoplite/backend /opt/shoplite-backend
cd /opt/shoplite-backend && npm install
cp .env.example .env                      # DB_HOST = database private IP, DB_USER, DB_PASSWORD
curl localhost:5000/api/health            # backend up, database up
```

The API then runs as a `systemd` service (`shoplite-backend.service`), so it starts at boot and restarts after a crash.

**3. Frontend server**

```bash
sudo dnf install -y git nodejs npm nginx
curl http://<backend-private-ip>:5000/api/health    # test the tier-to-tier connection first
cd shoplite/frontend && npm install && npm run build
sudo cp -r dist/* /var/www/shoplite/
sudo cp nginx/shoplite.conf /etc/nginx/conf.d/    # proxy_pass points to the backend private IP
sudo nginx -t && sudo systemctl reload nginx
```

The default Nginx server block had to be commented out so it would not compete with ShopLite on port 80.

---

## Part 2: Docker and Docker Compose

After the manual deployment worked, I containerized the stack. The goal: no hand-installing Node, Nginx or MariaDB on servers, and one command to start everything.

### What was added

```
.
├── docker-compose.yml        # runs db, backend and frontend together
├── .env.example              # template for passwords (real .env is never committed)
├── backend/
│   ├── Dockerfile            # Node image, runs server.js as a non-root user
│   └── .dockerignore
├── frontend/
│   ├── Dockerfile            # multi-stage: build with Node, serve with Nginx
│   └── .dockerignore
└── docker/                   # database initialization files
```  |__ db-user.sh


### How it works

- **Backend image:** a small Node image. Dependencies are installed before the code is copied, so rebuilds reuse Docker's cache. It runs as the unprivileged `node` user.
- **Frontend image (two stages):** stage 1 uses Node to run `npm run build`. Stage 2 starts from a clean Nginx image and copies in only the built files and the Nginx config. The final image contains no Node and no source code. The backend address in the Nginx config is replaced by the service name `backend`, so no IP addresses are needed.
- **Database:** the official MariaDB image, not a custom one. Files in `/docker-entrypoint-initdb.d/` create the schema and the application user the first time the database starts with an empty volume. Data is kept in the named volume `db_data`.
- **Compose:** only the frontend publishes a port (80). The backend and database are reachable only on Docker's private network, which mirrors the security-group design from Part 1.
- **Health checks and startup order:** the database waits until it accepts connections, the backend starts after the database is healthy, and the frontend starts after the backend reports healthy at `/api/health`.
- **Restart policy:** `restart: unless-stopped`, so containers come back after a reboot, similar to the `systemd` service in Part 1.

![docker compose ps output](docs/screenshots/docker-compose-ps.png)

---

## Run it locally

Requires Docker with Compose.

```bash
git clone https://github.com/gharsh-91/shoplite.git
cd shoplite
cp .env.example .env        # then edit .env and set real passwords (letters and digits only)
docker compose up --build -d
docker compose ps           # db and backend should show "healthy"
curl http://localhost/api/health
```

Open <http://localhost>. Useful commands:

```bash
docker compose logs -f backend     # live logs for one service
docker compose down                # stop and remove containers (data is kept)
docker compose down -v             # also delete the database volume (full reset)
```

> The database initialization files run **only when the data volume is empty**. If you change the passwords or the schema after the first start, run `docker compose down -v` and start again.

---

## Deploy the Docker version on EC2

1. Launch an Amazon Linux 2023 `t3.micro` in the public subnet of the VPC, with a security group allowing HTTP 80 from anywhere and SSH 22 from my IP.
2. Install Docker, the Compose plugin and the buildx plugin (Compose needs buildx 0.17 or newer to build images):

   ```bash
   sudo dnf install -y docker git
   sudo systemctl enable --now docker
   sudo mkdir -p /usr/local/lib/docker/cli-plugins
   sudo curl -SL https://github.com/docker/compose/releases/latest/download/docker-compose-linux-x86_64 -o /usr/local/lib/docker/cli-plugins/docker-compose
   sudo curl -SL https://github.com/docker/buildx/releases/download/v0.19.3/buildx-v0.19.3.linux-amd64 -o /usr/local/lib/docker/cli-plugins/docker-buildx
   sudo chmod +x /usr/local/lib/docker/cli-plugins/*
   ```

3. Add swap so the React build does not run out of memory on a 1 GB instance:

   ```bash
   sudo dd if=/dev/zero of=/swapfile bs=128M count=16
   sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile
   ```

4. Clone, configure and start:

   ```bash
   git clone https://github.com/gharsh-91/shoplite.git && cd shoplite
   cp .env.example .env && nano .env
   docker compose up --build -d
   curl localhost/api/health
   ```

5. Open `http://<instance-public-ip>`.

![Running on EC2](docs/screenshots/ec2-instance.png)

---

## Security design

- **One public entry point.** Only port 80 on the frontend is open to the internet. The backend and database are reachable only from the tier directly in front of them.
- **Security-group chaining.** Rules use security-group IDs as the source, so they keep working if IP addresses change.
- **SSH restricted** to a single IP address, with key-based login only.
- **Least privilege in the database.** The application connects as a dedicated user limited to the `shoplite` database, not as `root`.
- **No secrets in Git.** `.env` is ignored by Git. `.env.example` contains placeholders only. Private keys (`.pem`) are never stored in the repo.
- **Private networking between tiers.** Servers talk over private IPs (manual setup) or the Docker network (container setup).

---

## Problems I ran into and how I fixed them

| Problem | Cause | Fix |

| SSH to a new instance timed out | The instance was launched in a private subnet (no route to the internet gateway) and had no public IP | Relaunched in the public subnet with auto-assign public IP enabled |
| `UNPROTECTED PRIVATE KEY FILE` on Windows | The `.pem` file was readable by other users | Removed inherited permissions with `icacls` and granted read access to my user only |
| `git: command not found` | Amazon Linux does not include Git by default | `sudo dnf install -y git` |
| Backend returned `ER_ACCESS_DENIED_ERROR` | The database user was missing, so first-start initialization had failed | Fixed the init file and reset the volume with `docker compose down -v` |
| Database container failed with a SQL syntax error near `EXISTS` | I had written `CREATE USER IF EXISTS` instead of `IF NOT EXISTS` | Corrected the statement and reset the volume |
| Frontend showed the Nginx welcome page | The default Nginx site was still active on port 80 | Disabled the default server block / replaced `default.conf` |
| `compose build requires buildx 0.17.0 or later` | The Amazon Linux Docker package had no recent buildx plugin | Installed the buildx plugin manually into the Docker CLI plugins folder |
| Docker files ended up inside a nested `shoplite-main` folder on GitHub | I copied from a ZIP download, which has no Git history | Cloned the fork properly, moved the files to the repo root and pushed again |
| React build risked running out of memory on `t3.micro` | 1 GB RAM is tight for a Vite build | Added a 2 GB swap file |

---

## What I would change for production

This is a learning and portfolio deployment. For real traffic, I would:

- Put the backend and database in **private subnets** and add a **NAT gateway** for outbound access.
- Add an **Application Load Balancer** and an **Auto Scaling group** across two Availability Zones.
- Move the database to **Amazon RDS** (Multi-AZ, automated backups) instead of a container or an EC2 server.
- Add **HTTPS** with a domain in Route 53 and a certificate.
- Define the infrastructure with **Terraform** so the environment is reproducible and reviewable.
- Add a **CI/CD pipeline** (GitHub Actions) that builds images, pushes them to **Amazon ECR** and deploys automatically.
- Add monitoring and alerts with **CloudWatch**, and store secrets in **Secrets Manager** or **Parameter Store**.

---

## Cost notes

Three `t3.micro` instances, or an idle RDS database, can add up quickly. When not demoing, I stop the instances (stopping keeps the setup). Elastic IPs that are not attached to a running instance, NAT gateways and leftover volumes keep billing, so I check for them after cleaning up.

---

## License and credit

Application code: [awsdevop183/shoplite](https://github.com/awsdevop183/shoplite). Deployment work, Docker configuration and documentation in this fork: [gharsh-91](https://github.com/gharsh-91).
