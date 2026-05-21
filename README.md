# 시스템 관제 자동화 스크립트 개발

## 1. 미션 개요

본 문서는 OrbStack Ubuntu Linux 환경에서 Agent App을 배포하고, 서버 운영에 필요한 기본 보안 설정, 방화벽 정책, 계정/그룹 기반 권한 분리, 환경 변수 구성, 애플리케이션 실행, 시스템 모니터링 자동화를 수행한 내역을 정리한 문서이다.

주요 수행 범위는 다음과 같다.

- SSH 접속 포트 변경: `20022`
- Root 원격 접속 차단
- firewalld 기반 방화벽 구성
- 인바운드 허용 포트 제한: `20022/tcp`, `15034/tcp`
- 역할 기반 계정 및 그룹 생성
- `AGENT_HOME` 기준 디렉토리 구조 구성
- ACL 기반 접근 권한 설정
- Agent App 실행 환경 구성
- `monitor.sh`를 통한 프로세스, 포트, 리소스 모니터링
- `agent-admin` 계정의 crontab을 통한 매분 자동 실행 등록

---

## 2. 실습 환경

| 항목 | 값 |
|---|---|
| 실행 환경 | OrbStack Ubuntu |
| OS | Ubuntu 22 이상 계열 |
| 방화벽 | firewalld |
| SSH 포트 | 20022 |
| App 포트 | 15034 |
| App 실행 계정 | agent-admin |
| 모니터링 스크립트 경로 | `/home/agent-admin/agent-app/bin/monitor.sh` |
| 모니터링 로그 경로 | `/var/log/agent-app/monitor.log` |

---


## 3. 디렉토리 구조

구성한 디렉토리 구조는 다음과 같다.

```bash
/home/agent-admin
└── agent-app
    ├── agent-app-linux-x86
    ├── agent-app-linux-arm64
    ├── upload_files
    ├── api_keys
    │   ├── secret.key
    │   └── t_secret.key
    └── bin
        ├── start-agent.sh
        └── monitor.sh

/var/log/agent-app
├── agent-app.out
├── agent-app.pid
├── monitor.log
└── monitor-cron.out
```


## 4. SSH 보안 설정
SSH 접속 포트를 기본 22에서 20022로 변경하였다.

### 4.1 필요한 패키지 설치
```bash
apt install openssh-server -y
```

### 4.2 설정파일
```bash
/etc.ssh/sshd_config
```

### 4.3 확인 명령어
```bash
ajdcnd1310021@ubuntu:~$ grep -E '^(Port|PermitRootLogin)' /etc/ssh/sshd_config
Port 20022
PermitRootLogin no
```

```bash
ajdcnd1310021@ubuntu:~$ ss -tulnp | grep -E ':(20022|22)\s'
tcp   LISTEN 0      4096                  [::]:20022         [::]:*      
```

## 5. 방화벽 설정

### 5.1 허용 포트 설정
|포트|용도|
|---|---|
|20022/tcp|	SSH |
|15034/tcp|	Agent App |

### 5.2 패키지 설치
```
apt install firewalld -y
```

### 5.3 firewalld 활성화
```bash
sudo systemctl enable firewalld
sudo systemctl restart firewalld
```

### 5.4 설정 & 확인 명령어
```bash
ajdcnd1310021@ubuntu:~$ sudo firewall-cmd --permanent --add-port=20022/tcp
success
ajdcnd1310021@ubuntu:~$ sudo firewall-cmd --permanent --add-port=15034/tcp
success
ajdcnd1310021@ubuntu:~$ sudo firewall-cmd --ermanent --remove-service=ssh

ajdcnd1310021@ubuntu:~$ sudo firewall-cmd --reload
success
ajdcnd1310021@ubuntu:~$ sudo firewall-cmd --list-all
public (default, active)
  target: default
  ingress-priority: 0
  egress-priority: 0
  icmp-block-inversion: no
  interfaces: 
  sources: 
  services: dhcpv6-client
  ports: 20022/tcp 15034/tcp
  protocols: 
  forward: yes
  masquerade: no
  forward-ports: 
  source-ports: 
  icmp-blocks: 
  rich rules: 

```

## 6. 계정 및 그룹 구성

### 6.1 생성 계정 & 그룹 

| 계정          | 역할                     |
| ----------- | ---------------------- |
| agent-admin | 운영/관리, App 실행, cron 실행 |
| agent-dev   | 개발/운영, monitor.sh 작성자  |
| agent-test  | QA/테스트                 |


| 그룹           | 포함 계정                              |
| ------------ | ---------------------------------- |
| agent-common | agent-admin, agent-dev, agent-test |
| agent-core   | agent-admin, agent-dev             |


### 6.2 수행 명령어
```bash
ajdcnd1310021@ubuntu:~$ sudo groupadd agent-common
ajdcnd1310021@ubuntu:~$ sudo groupadd agent-core

ajdcnd1310021@ubuntu:/etc$ sudo adduser agent-admin
ajdcnd1310021@ubuntu:/etc$ sudo adduser agent-dev
ajdcnd1310021@ubuntu:/etc$ sudo adduser agnet-test

sudo usermod -aG agent-common,agent-core agent-admin
sudo usermod -aG agent-common,agent-core agent-dev
sudo usermod -aG agent-common agent-test
```


### 6.3 확인 
```bash
ajdcnd1310021@ubuntu:/etc$ id agent-admin
uid=1002(agent-admin) gid=1002(agent-admin) groups=1002(agent-admin),100(users),1000(agent-common),1001(agent-core)
ajdcnd1310021@ubuntu:/etc$ id agent-dev
uid=1003(agent-dev) gid=1003(agent-dev) groups=1003(agent-dev),100(users),1000(agent-common),1001(agent-core)
ajdcnd1310021@ubuntu:/etc$ id agent-test
uid=1004(agent-test) gid=1004(agent-test) groups=1004(agent-test),100(users),1000(agent-common)
```


## 7. 디렉토리 및 권한 구성

### 7.1 디랙토리 생성
```bash
sudo mkdir -p /home/agent-admin/agent-app
sudo mkdir -p /home/agent-admin/agent-app/upload_files
sudo mkdir -p /home/agent-admin/agent-app/api_keys
sudo mkdir -p /home/agent-admin/agent-app/bin
sudo mkdir -p /var/log/agent-app
```


### 7.2 권한 정책 
| 경로                            | 소유자         | 그룹           | 권한  | 정책        |
| ----------------------------- | ----------- | ------------ | --- | --------- |
| `/home/agent-admin/agent-app` | agent-admin | agent-common | 750 | 앱 기본 경로   |
| `$AGENT_HOME/upload_files`    | agent-admin | agent-common | 770 | 공통 업로드 영역 |
| `$AGENT_HOME/api_keys`        | agent-admin | agent-core   | 770 | 핵심 보안 영역  |
| `/var/log/agent-app`          | agent-admin | agent-core   | 770 | 로그 저장 영역  |
| `$AGENT_HOME/bin/monitor.sh`  | agent-dev   | agent-core   | 750 | 모니터링 스크립트 |


### 7.3 권한 설정 명령어 
```bash
sudo chown -R agent-admin:agent-common /home/agent-admin/agent-app
sudo chown -R agent-admin:agent-common /home/agent-admin/agent-app/upload_files
sudo chown -R agent-admin:agent-core /home/agent-admin/agent-app/api_keys
sudo chown -R agent-admin:agent-core /var/log/agent-app

sudo chmod 750 /home/agent-admin/agent-app
sudo chmod 770 /home/agent-admin/agent-app/upload_files
sudo chmod 770 /home/agent-admin/agent-app/api_keys
sudo chmod 770 /var/log/agent-app
```

### 7.4 ACL 설정 

upload_files는 agent-common 그룹이 읽기/쓰기 가능하도록 설정하였다.

```bash
sudo setfacl -m g:agent-common:rwx /home/agent-admin/agent-app/upload_files
sudo setfacl -m d:g:agent-common:rwx /home/agent-admin/agent-app/upload_files
```

api_keys와 /var/log/agent-app는 agent-core 그룹만 접근 가능하도록 설정하였다.

```bash
sudo setfacl -m g:agent-core:rwx /home/agent-admin/agent-app/api_keys
sudo setfacl -m d:g:agent-core:rwx /home/agent-admin/agent-app/api_keys

sudo setfacl -m g:agent-core:rwx /var/log/agent-app
sudo setfacl -m d:g:agent-core:rwx /var/log/agent-app
```

### 7.5 권한 확인 
```bash
ajdcnd1310021@ubuntu:~$ sudo ls -ld /home/agent-admin/agent-app
sudo ls -ld /home/agent-admin/agent-app/upload_files
sudo ls -ld /home/agent-admin/agent-app/api_keys
sudo ls -ld /var/log/agent-app
drwxr-x--- 1 agent-admin agent-common 146 May 21 22:26 /home/agent-admin/agent-app
drwxrwx---+ 1 agent-admin agent-common 0 May 21 22:26 /home/agent-admin/agent-app/upload_files
drwxrwx---+ 1 agent-admin agent-core 44 May 21 22:26 /home/agent-admin/agent-app/api_keys
drwxrwx---+ 1 agent-admin agent-core 132 May 21 21:45 /var/log/agent-app
```

### 7.6 ACL 확인 
```bash
ajdcnd1310021@ubuntu:~$ sudo getfacl /home/agent-admin/agent-app/upload_files
sudo getfacl /home/agent-admin/agent-app/api_keys
sudo getfacl /var/log/agent-app

getfacl: Removing leading '/' from absolute path names
# file: home/agent-admin/agent-app/upload_files
# owner: agent-admin
# group: agent-common
user::rwx
group::rwx
group:agent-common:rwx
mask::rwx
other::---
default:user::rwx
default:group::rwx
default:group:agent-common:rwx
default:mask::rwx
default:other::---

getfacl: Removing leading '/' from absolute path names
# file: home/agent-admin/agent-app/api_keys
# owner: agent-admin
# group: agent-core
user::rwx
group::rwx
group:agent-core:rwx
mask::rwx
other::---
default:user::rwx
default:group::rwx
default:group:agent-core:rwx
default:mask::rwx
default:other::---

getfacl: Removing leading '/' from absolute path names
# file: var/log/agent-app
# owner: agent-admin
# group: agent-core
user::rwx
group::rwx
group:agent-core:rwx
mask::rwx
other::---
default:user::rwx
default:group::rwx
default:group:agent-core:rwx
default:mask::rwx
default:other::---
```

## 8. 어플리케이션 실행 환경 구성

### 8.1  환경 변수 파일 경로
/home/agent-admin/agent-app/.agent-env

### 8.2 설정 내용 
```bash
export AGENT_HOME="/home/agent-admin/agent-app"
export AGENT_PORT="15034"
export AGENT_UPLOAD_DIR="/home/agent-admin/agent-app/upload_files"
export AGENT_KEY_PATH="/home/agent-admin/agent-app/api_keys"
export AGENT_LOG_DIR="/var/log/agent-app"
```

### 8.3 키 파일 생성 확인
```
agent-admin@ubuntu:~/agent-app$ cat $AGENT_HOME/api_keys/t_secret.key
agent_api_key_test
```

## 9. App 실행 

```bash
ajdcnd1310021@ubuntu:~$ sudo -iu agent-admin
agent-admin@ubuntu:~/agent-app$ ./bin/start-agent.sh 
====== AGENT APP START ======
AGENT_HOME=/home/agent-admin/agent-app
AGENT_PORT=15034
AGENT_UPLOAD_DIR=/home/agent-admin/agent-app/upload_files
AGENT_KEY_PATH=/home/agent-admin/agent-app/api_keys
AGENT_LOG_DIR=/var/log/agent-app

[INFO] Detected architecture: x86_64
[INFO] Executing app binary: /home/agent-admin/agent-app/agent-app-linux-x86
>>> Starting Agent Boot Sequence...
[1/5] Checking User Account               [OK]
   ... Running as service user 'agent-admin' (uid=1000)
[2/5] Verifying Environment Variables     [OK]
   ... All required Envs correct
[3/5] Checking Required Files             [OK]
   ... Verified 'secret.key' with correct key string.
[4/5] Checking Port Availability          [OK]
   ... Port 15034 is available.
[5/5] Verifying Log Permission            [OK]
   ... Log directory is writable: /var/log/agent-app
------------------------------------------------------------
All Boot Checks Passed!
Agent READY
2026-05-21 23:12:19,098 [INFO] [SafetyGuard] Process priority lowered (nice=10).
2026-05-21 23:12:19,098 [INFO] Agent listening at port 15034
2026-05-21 23:12:19,098 [INFO] === Agent Worker Started ===
2026-05-21 23:12:19,098 [INFO]    > Cycle: 0 -> 256MB/Lv10 -> 0
2026-05-21 23:12:19,098 [INFO] --- Step Info: Mode=UP, CPU Lv=1, Mem=0MB ---
2026-05-21 23:12:19,110 [INFO] [Memory] Increasing... (+25 MB) Total: 25 MB
2026-05-21 23:12:19,110 [INFO] [CPU] Occupy core for 1s (Level 1)
2026-05-21 23:12:21,118 [INFO] --- Step Info: Mode=UP, CPU Lv=2, Mem=25MB ---
2026-05-21 23:12:21,125 [INFO] [Memory] Increasing... (+25 MB) Total: 50 MB
2026-05-21 23:12:21,125 [INFO] [CPU] Occupy core for 2s (Level 2)
```

## 10. monitor.sh 구현 

### 10.1 권한 정책 
| 항목         | 값           |
| ---------- | ----------- |
| 소유자        | agent-dev   |
| 그룹         | agent-core  |
| 권한         | 750         |
| cron 실행 계정 | agent-admin |

### 10.2 확인 명령
```bash
agent-admin@ubuntu:~/agent-app$  stat -c '%a %U %G %n' /home/agent-admin/agent-app/bin/monitor.sh
750 agent-dev agent-core /home/agent-admin/agent-app/bin/monitor.sh
```
### 10.3 monotor.log 누적 기록 확인 
```
agent-admin@ubuntu:~/agent-app$ tail -n 20 /var/log/agent-app/monitor.log
[2026-05-21 22:54:02] PID:1193 CPU:3.3% MEM:5.2% DISK_USED:1%
[2026-05-21 22:55:01] PID:1193 CPU:4.1% MEM:5.2% DISK_USED:1%
[2026-05-21 22:56:02] PID:1193 CPU:4.9% MEM:5.2% DISK_USED:1%
[2026-05-21 22:57:01] PID:1193 CPU:4.9% MEM:5.2% DISK_USED:1%
[2026-05-21 22:58:02] PID:1193 CPU:6.5% MEM:5.2% DISK_USED:1%
[2026-05-21 22:59:01] PID:1193 CPU:4.1% MEM:5.2% DISK_USED:1%
```

## 11. cron 자동 실행 등록 확인
```
* * * * * AGENT_HOME=/home/agent-admin/agent-app AGENT_PORT=15034 AGENT_LOG_DIR=/var/log/agent-app /home/agent-admin/agent-app/bin/monitor.sh >> /var/log/agent-app/monitor-cron.out 2>&1
```




## OrbStack 에서 스크립트 실행 명령어 

```bash
orb push -m ubuntu ./setup-agent-env.sh /home/$(whoami)/setup-agent-env.sh
orb push -m ubuntu ./agent-app.zip /home/$(whoami)/agent-app.zip


ajdcnd1310021@ubuntu:~$ chmod +x ~/setup-agent-env.sh
ajdcnd1310021@ubuntu:~$ sudo bash setup-agent-env.sh agent-app.zip
sudo -u agent-admin -g agent-core /home/agent-admin/agent-app/bin/monitor.sh

sudo tail -n 100 /var/log/agent-app/agent-app.out
sudo tail -f -n 20 /var/log/agent-app/monitor.log
```




