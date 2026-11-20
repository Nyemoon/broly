# 🧪 vm-lab

Laboratório local para aprender a **subir VMs, tirar snapshots e configurar servidores com Ansible**, tudo reproduzível a partir de arquivos e comandos. Roda no Arch Linux com **KVM/QEMU + libvirt**, usa uma *cloud image* do Ubuntu 24.04 e é configurado pelo **cloud-init** (primeiro boot) e pelo **Ansible** (depois).

A ideia central: a VM é descartável. Dá para destruí-la, recriá-la do zero em segundos, estragá-la de propósito e voltar ao estado anterior.

---

## Índice

- [Visão geral](#visão-geral)
- [Resultados medidos](#resultados-medidos)
- [Requisitos](#requisitos)
- [Estrutura do projeto](#estrutura-do-projeto)
- [1. Preparar o host](#1-preparar-o-host)
- [2. Imagem base e disco da VM](#2-imagem-base-e-disco-da-vm)
- [3. cloud-init](#3-cloud-init)
- [4. Criar a VM manualmente](#4-criar-a-vm-manualmente)
- [5. Snapshots](#5-snapshots)
- [6. IP fixo](#6-ip-fixo)
- [7. Automatizando com o lab.sh](#7-automatizando-com-o-labsh)
- [8. Ansible](#8-ansible)
- [9. Idempotência](#9-idempotência)
- [10. Experimentos](#10-experimentos)
- [Solução de problemas](#solução-de-problemas)
- [Segurança: só para laboratório](#segurança-só-para-laboratório)
- [Próximos passos](#próximos-passos)

---

## Visão geral

```mermaid
flowchart LR
    A["Imagem base<br/>(Ubuntu 24.04 cloud image)"] --> B["Disco da VM<br/>(qcow2 em camada)"]
    B --> C["cloud-init<br/>(usuário + chave SSH)"]
    C --> D["SSH"]
    D --> E["Ansible<br/>(estado desejado)"]
    E --> F["Snapshot<br/>(ponto de retorno)"]
```

| Camada | O que faz |
|---|---|
| **KVM / QEMU** | KVM usa a virtualização do processador (`/dev/kvm`); o QEMU emula o resto da máquina. |
| **libvirt** | Serviço que gerencia VMs, redes e snapshots (`virsh`, `virt-install`). |
| **Imagem base** | Disco do Ubuntu já instalado, somente leitura. Serve de molde. |
| **Disco da VM** | Camada *copy-on-write* (qcow2) sobre a imagem base. Só guarda o que mudou. |
| **cloud-init** | No primeiro boot, cria o usuário e instala a chave SSH. |
| **Ansible** | Leva o sistema ao estado descrito no playbook, de forma idempotente. |

---

## Resultados medidos

Medidos no meu notebook (Arch Linux, VM com 2 vCPUs e 2 GiB de RAM):

| Operação | Tempo |
|---|---|
| `destroy` (apagar VM e disco) | 4,6 s |
| `up` (VM do zero, com SSH e cloud-init prontos) | 35,8 s |
| `reset` (voltar a um snapshot e ligar) | 20,8 s |

---

## Requisitos

- Linux com virtualização por hardware ativa (`/dev/kvm` existente). Testado no Arch Linux.
- `qemu-desktop`, `libvirt`, `virt-install`, `dnsmasq` e `ansible`.
- Conexão com a internet (para baixar a imagem e os pacotes da VM).

Versões usadas: ansible-core 2.22.0, Ubuntu 24.04.5 LTS (guest), Python 3.14 (host).

---

## Estrutura do projeto

```text
vm-lab/
├── ansible/
│   ├── ansible.cfg        # inventário padrão e interpretador Python
│   ├── inventory.ini      # onde está a VM e como conectar
│   └── site.yml           # playbook: o estado desejado da VM
├── cloud-init/
│   └── user-data          # cria o usuário "deploy" com a chave pública
├── scripts/
│   └── lab.sh             # up, status, ssh, snapshot, start, reset, destroy
├── .gitignore             # nunca versionar discos, imagens e chaves privadas
├── LICENSE                # Licença MIT
└── README.md
```

Os arquivos grandes (imagem base e discos `.qcow2`) ficam em `/var/lib/libvirt/images/`, fora do repositório.

---

## 1. Preparar o host

**Confirmar que o KVM está disponível:**

```bash
ls -l /dev/kvm
lscpu | grep -i virtualiza      # em sistema em inglês: grep -i virtualization
```

Se o `/dev/kvm` não existir, ative a virtualização (VT-x / AMD-V / SVM) na BIOS/UEFI.

**Atualizar o sistema e instalar as ferramentas:**

```bash
sudo pacman -Syu
sudo pacman -S qemu-desktop libvirt virt-install dnsmasq ansible
```

> ⚠️ No Arch, nunca use `pacman -Sy pacote` (sincroniza sem atualizar). Uma atualização parcial causa erros de dependência, como o de `nettle` que aparece em [Solução de problemas](#solução-de-problemas). Se houver kernel novo na atualização, reinicie antes de continuar.

**Ligar o libvirt e liberar o seu usuário:**

```bash
sudo systemctl enable --now libvirtd.service
sudo usermod -aG libvirt $USER
```

Saia da sessão e entre de novo (o grupo só vale em um novo login) e confira com `groups`.

**Apontar o `virsh` para o libvirt de sistema** (sem isso, ele usa o libvirt de usuário e não enxerga as VMs):

```bash
echo 'export LIBVIRT_DEFAULT_URI=qemu:///system' >> ~/.zshrc   # ou ~/.bashrc
```

Abra um terminal novo e confira:

```bash
virsh uri                    # qemu:///system
virsh net-list --all         # deve listar a rede "default"
```

**Ativar a rede virtual:**

```bash
virsh net-start default
virsh net-autostart default
ip -br addr show virbr0      # 192.168.122.1/24
```

A `virbr0` aparece `DOWN` enquanto não houver VM ligada, e isso é normal.

---

## 2. Imagem base e disco da VM

**Baixar a cloud image do Ubuntu 24.04** (o `-C -` retoma o download se a conexão cair):

```bash
sudo curl -L -C - -o /var/lib/libvirt/images/noble-server-cloudimg-amd64.img \
  https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
```

**Conferir a integridade:**

```bash
sudo curl -L -o /var/lib/libvirt/images/SHA256SUMS \
  https://cloud-images.ubuntu.com/noble/current/SHA256SUMS

sudo sh -c 'cd /var/lib/libvirt/images && sha256sum -c SHA256SUMS --ignore-missing'
# esperado: noble-server-cloudimg-amd64.img: OK
```

**Inspecionar a imagem:**

```bash
sudo qemu-img info /var/lib/libvirt/images/noble-server-cloudimg-amd64.img
```

Repare em `file format: qcow2`, `virtual size: 3.5 GiB` e `disk size: 593 MiB`. Essa imagem nunca é modificada.

**Criar o disco da VM como camada sobre a imagem base:**

```bash
sudo qemu-img create -f qcow2 -F qcow2 \
  -b /var/lib/libvirt/images/noble-server-cloudimg-amd64.img \
  /var/lib/libvirt/images/lab-vm.qcow2 20G

sudo qemu-img info /var/lib/libvirt/images/lab-vm.qcow2
```

O disco novo mostra `backing file` apontando para a imagem base, `virtual size: 20 GiB` e `disk size` de poucas centenas de KiB, porque ele só guarda o que mudar. O cloud-init expande o sistema de arquivos para ocupar os 20 GiB no primeiro boot.

---

## 3. cloud-init

A cloud image vem sem senha e sem chave. O cloud-init lê o `user-data` no primeiro boot e prepara o acesso.

**Chave SSH exclusiva do laboratório:**

```bash
ssh-keygen -t ed25519 -f ~/.ssh/lab_vm -N "" -C "lab-vm"
```

A chave **privada** (`~/.ssh/lab_vm`) nunca sai da máquina nem vai para o git. A **pública** (`.pub`) vai para dentro da VM.

**Gerar o `user-data`** (o do repositório contém a *minha* chave pública; gere o seu):

```bash
mkdir -p cloud-init
cat > cloud-init/user-data <<EOF
#cloud-config
hostname: lab-vm
ssh_pwauth: false
users:
  - name: deploy
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - $(cat ~/.ssh/lab_vm.pub)
EOF
```

- `ssh_pwauth: false` desliga o login por senha; só entra quem tem a chave.
- `NOPASSWD` dá `sudo` sem senha ao usuário `deploy`, que o Ansible precisa. Aceitável em laboratório.

**`.gitignore`:**

```bash
printf '.venv/\n*.qcow2\n*.img\n*.key\nid_*\n' > .gitignore
```

---

## 4. Criar a VM manualmente

Antes de usar o script, vale fazer uma vez à mão para entender cada peça.

```bash
osinfo-query os | grep ubuntu24      # confirma o nome ubuntu24.04

virt-install \
  --connect qemu:///system \
  --name lab-vm \
  --memory 2048 --vcpus 2 \
  --disk path=/var/lib/libvirt/images/lab-vm.qcow2 \
  --import \
  --os-variant ubuntu24.04 \
  --network network=default \
  --cloud-init user-data=$HOME/vm-lab/cloud-init/user-data \
  --graphics none \
  --noautoconsole
```

- `--import` diz que o disco já tem um sistema; não há instalação, só boot.
- `--cloud-init` empacota o `user-data` num mini disco que a VM lê no primeiro boot.
- O aviso sobre 3072 MiB de memória recomendada é genérico. Uma cloud image de servidor roda bem com 2 GiB.

**Conferir e entrar:**

```bash
virsh list --all
virsh domifaddr lab-vm                       # espere ~1 minuto pelo IP
ssh -i ~/.ssh/lab_vm deploy@IP_DA_VM
```

Dentro da VM:

```bash
cloud-init status --wait     # status: done
hostname                     # lab-vm
whoami                       # deploy
df -h /                      # ~19G (o disco foi expandido)
```

---

## 5. Snapshots

Um snapshot guarda o estado do disco num ponto no tempo. Tirá-lo com a VM **desligada** deixa o snapshot pequeno e consistente.

```bash
virsh shutdown lab-vm                        # pede o desligamento (pode levar um tempo)
virsh domstate lab-vm --reason               # confirma "shut off"

virsh snapshot-create-as lab-vm --name limpo \
  --description "VM recem-criada, cloud-init concluido"
virsh snapshot-list lab-vm
```

Se a VM não desligar, `virsh destroy lab-vm` equivale a puxar da tomada (não apaga a VM).

**Quebrar de propósito e voltar:**

```bash
virsh start lab-vm
ssh -i ~/.ssh/lab_vm deploy@IP_DA_VM
# dentro da VM:
touch ~/depois-do-snapshot.txt
sudo apt update && sudo apt install -y tree
sudo chmod 000 /usr/bin/sudo
exit

virsh snapshot-revert lab-vm limpo
virsh start lab-vm
```

Depois da reversão, o arquivo e o `tree` desapareceram e o `sudo` voltou ao normal (`-rwsr-xr-x`).

> ⚠️ Snapshot **não é backup**: ele vive dentro do `lab-vm.qcow2` e depende da imagem base. Se esses arquivos forem apagados, os snapshots vão junto.

---

## 6. IP fixo

Sem reserva, cada VM recriada recebe um IP diferente do DHCP. A solução é fixar o MAC da VM e reservar um IP para ele:

```bash
virsh net-update default add ip-dhcp-host \
  "<host mac='52:54:00:00:00:10' name='lab-vm' ip='192.168.122.50'/>" \
  --live --config

virsh net-dumpxml default | grep "host mac"
```

E o `virt-install` passa a usar `--network network=default,mac=52:54:00:00:00:10`. Desde então, a VM volta sempre para `192.168.122.50`.

---

## 7. Automatizando com o lab.sh

O `scripts/lab.sh` junta tudo o que foi feito à mão:

```bash
chmod +x scripts/lab.sh
./scripts/lab.sh                       # lista os comandos
```

| Comando | O que faz |
|---|---|
| `up` | Cria o disco, cria a VM e espera o SSH e o cloud-init. |
| `status` | Mostra estado, IP e snapshots. |
| `ssh [comando]` | Entra na VM ou roda um comando nela, sem trocar de prompt. |
| `snapshot [nome]` | Desliga a VM e cria um snapshot (padrão: `limpo`). |
| `start` | Liga a VM e espera o SSH. |
| `reset [nome]` | Volta ao snapshot e liga a VM (padrão: `limpo`). |
| `destroy [-y]` | Apaga a VM, os snapshots e o disco; preserva a imagem base. |

**Fluxo típico:**

```bash
time ./scripts/lab.sh destroy -y
time ./scripts/lab.sh up
./scripts/lab.sh ssh 'hostname && whoami'
./scripts/lab.sh snapshot limpo
./scripts/lab.sh start
./scripts/lab.sh ssh 'touch ~/estrago.txt'
time ./scripts/lab.sh reset
./scripts/lab.sh ssh 'ls -a ~'          # o estrago.txt sumiu
```

Dois detalhes de implementação:

- **`export LC_ALL=C`:** o `virsh` traduz as mensagens (`desligado` no lugar de `shut off`), e o script compara esses textos.
- **`SSH_OPTS` desliga a verificação de `known_hosts`:** uma VM recriada ganha uma identidade SSH nova, e o SSH recusaria a conexão. Isso é aceitável só neste laboratório.

---

## 8. Ansible

O Ansible precisa saber **onde** estão as máquinas (inventário) e **como** conectar.

**`ansible/ansible.cfg`:**

```ini
[defaults]
inventory = inventory.ini
interpreter_python = auto_silent
```

**`ansible/inventory.ini`:**

```ini
[lab]
lab-vm ansible_host=192.168.122.50

[lab:vars]
ansible_user=deploy
ansible_ssh_private_key_file=~/.ssh/lab_vm
ansible_ssh_common_args='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes'
```

O Ansible só lê o `ansible.cfg` da **pasta atual**, então rode os comandos de dentro de `ansible/`.

**Primeiro contato:**

```bash
cd ansible
ansible --version
ansible lab -m ping                          # "ping": "pong"
ansible lab -a "uname -r"
ansible lab -m setup -a "filter=ansible_distribution*"
```

O `ping` do Ansible não é o ICMP: ele conecta por SSH, confere o Python da VM e responde `pong`. Se passar, rede, chave, usuário e Python estão certos. O módulo `command` sempre reporta `CHANGED`, porque não tem como saber se o comando altera algo; os módulos "de verdade" só marcam `changed` quando mexem em alguma coisa.

**`ansible/site.yml`:**

```yaml
- name: Preparar a lab-vm
  hosts: lab
  become: true
  tasks:
    - name: Instalar pacotes básicos
      ansible.builtin.apt:
        name:
          - tree
          - htop
          - curl
        state: present
        update_cache: true
        cache_valid_time: 3600

    - name: Criar arquivo de identificação do laboratório
      ansible.builtin.copy:
        dest: /etc/lab-vm.txt
        content: "Gerenciada pelo Ansible\n"
        mode: "0644"

    - name: Garantir que o SSH está ativo
      ansible.builtin.service:
        name: ssh
        state: started
        enabled: true
```

**Validar, simular e aplicar:**

```bash
ansible-playbook site.yml --syntax-check
ansible-playbook site.yml --check --diff     # simula e mostra o que mudaria
ansible-playbook site.yml                    # aplica
ansible-playbook site.yml                    # aplica de novo (idempotência)
```

> O `--check` falha com `No package matching 'tree'` numa VM recém-criada, porque a cloud image vem sem a lista de pacotes do apt e o `--check` simula o `update_cache`. Rode `./scripts/lab.sh ssh 'sudo apt-get update'` antes (e deixe terminar).

---

## 9. Idempotência

Um playbook **descreve o estado desejado**, não uma sequência de comandos. Se a máquina já está nesse estado, o Ansible não faz nada. Rodar o mesmo playbook uma, duas ou cem vezes leva ao mesmo resultado, e isso permite aplicá-lo sem medo.

O sinal está no `PLAY RECAP`:

| Execução | `ok` | `changed` | Por quê |
|---|---|---|---|
| 1ª, VM recém-criada | 4 | **3** | Instalou os pacotes, criou o arquivo e habilitou o SSH. |
| 2ª, logo em seguida | 4 | **0** | Tudo já estava no estado desejado. |
| Depois de estragar à mão (remover o `tree` e editar o arquivo) | 4 | **2** | Corrigiu só os dois desvios; o SSH ficou intacto. |
| Seguinte | 4 | **0** | De volta ao estado desejado. |
| Depois de voltar ao snapshot `limpo` | 4 | **3** | Mesmo resultado da primeira execução. |
| Seguinte | 4 | **0** | Idempotente de novo. |

**Provando o desvio com `--diff`:**

```diff
TASK [Criar arquivo de identificação do laboratório]
--- before: /etc/lab-vm.txt
+++ after: /etc/lab-vm.txt
@@ -1 +1 @@
-alterado na mao
+Gerenciada pelo Ansible
```

**Por que a tarefa do SSH deu `changed` na primeira vez?** Antes do playbook, `systemctl is-enabled ssh` respondia `disabled` na imagem; o `enabled: true` do playbook foi o que mudou isso. Na segunda execução, já estava habilitado e a tarefa voltou a `ok`.

Duas consequências práticas:

1. **O playbook é a fonte da verdade.** Se alguém mexer à mão no servidor, a próxima execução desfaz o desvio.
2. **O ambiente é reproduzível.** Destruir a VM e aplicar de novo leva ao mesmo estado final.

---

## 10. Experimentos

Exercícios que ensinam mais que ler:

1. **Destruir e recriar do zero**, cronometrando (`destroy` + `up`).
2. **Quebrar e voltar:** apagar arquivos, remover pacotes, desabilitar o `sudo`, e reverter para o snapshot.
3. **Deixar o Ansible corrigir um desvio:** remover o `tree` à mão e rodar o playbook.
4. **Provar a reprodutibilidade:** voltar ao snapshot `limpo`, aplicar o playbook duas vezes e comparar com o resultado anterior (`changed=3`, depois `changed=0`).
5. **Guardar o estado configurado:**

```bash
./scripts/lab.sh snapshot pos-ansible
./scripts/lab.sh start
./scripts/lab.sh status
```

Com dois snapshots, `limpo` (recém-criada) e `pos-ansible` (já configurada), dá para escolher o ponto de partida: `./scripts/lab.sh reset pos-ansible`.

---

## Solução de problemas

| Sintoma | Causa provável | O que fazer |
|---|---|---|
| `a instalação de nettle quebra a dependência libnettle.so=8-64 necessária por wget` | Sistema desatualizado (atualização parcial) | `sudo pacman -Syu` e só então instalar as ferramentas. |
| O pacman pergunta por um provedor de `tessdata` | Dependência virtual do `tesseract` | Escolha o número de um idioma (por exemplo, o de português). Não aperte só Enter. |
| `Operation too slow. Less than 1 bytes/sec` em vários espelhos | Conexão instável | Tente de novo; se persistir, `sudo pacman -Syu --disable-download-timeout`. |
| `virsh` não mostra a VM | Está usando o libvirt de usuário | Defina `LIBVIRT_DEFAULT_URI=qemu:///system`. |
| `virbr0` aparece `DOWN` | Nenhuma VM conectada | Normal; sobe quando a VM liga. |
| `virsh shutdown` e a VM continua `running` | O sistema ainda está encerrando | Espere; se travar, `sudo poweroff` por SSH ou `virsh destroy`. |
| `virsh: command not found` ao rodar o `lab.sh` | O comando foi executado **dentro da VM** | Dê `exit`; o `lab.sh` roda no host. |
| `Permission denied (publickey)` | `user-data` sem a chave, ou chave errada | Confira o `user-data` e use `-i ~/.ssh/lab_vm`. |
| `ansible-playbook --check` com `No package matching` | Cache do apt vazio na VM nova | `./scripts/lab.sh ssh 'sudo apt-get update'` e esperar terminar. |
| `config file = None` no `ansible --version` | Comando rodado fora da pasta `ansible/` | `cd ansible`. |

---

## Segurança: só para laboratório

Estas escolhas simplificam o laboratório e **não devem ser copiadas para servidores reais**:

- `NOPASSWD` no `sudo` do usuário `deploy`.
- Chave SSH sem *passphrase*.
- `StrictHostKeyChecking=no` e `UserKnownHostsFile=/dev/null` (o `known_hosts` é uma proteção contra troca de máquina).
- Segredos fora do repositório: nunca versionar `~/.ssh/lab_vm`, `.qcow2` ou `.img`.

---

## Próximos passos

- Transformar o playbook em **role** e tirar a lista de pacotes das tarefas (variáveis).
- Provisionar a VM pelo próprio Ansible, com a coleção `community.libvirt`.
- Subir **várias VMs** (grupos `web` e `db`, ou distribuições diferentes).
- Proteger segredos com `ansible-vault`.
- Testar as roles com **Molecule**.
- Comparar com Terraform/OpenTofu para o provisionamento.

---

## Licença

Distribuído sob a licença **MIT**. Consulte o arquivo [LICENSE](./LICENSE) para mais detalhes.
