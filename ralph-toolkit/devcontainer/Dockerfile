FROM node:20

ARG TZ
ENV TZ="$TZ"

# Install basic development tools and iptables/ipset
RUN DEBIAN_FRONTEND=noninteractive apt-get update && apt-get install -y --no-install-recommends \
  tzdata \
  less \
  git \
  procps \
  sudo \
  fzf \
  zsh \
  man-db \
  unzip \
  gnupg2 \
  gh \
  iptables \
  ipset \
  iproute2 \
  dnsutils \
  aggregate \
  jq \
  emacs-nox \
  curl \
  locales \
  rsync \
  && apt-get clean && rm -rf /var/lib/apt/lists/*

# Configure system timezone to match host
RUN ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen

# Ensure default node user has access to /usr/local/share
RUN mkdir -p /usr/local/share/npm-global && \
  chown -R node:node /usr/local/share

ARG USERNAME=node

# Persist bash history.
RUN SNIPPET="export PROMPT_COMMAND='history -a' && export HISTFILE=/commandhistory/.bash_history" \
  && mkdir /commandhistory \
  && touch /commandhistory/.bash_history \
  && chown -R $USERNAME /commandhistory

# Set `DEVCONTAINER` environment variable to help with orientation
ENV DEVCONTAINER=true

# Create workspace and config directories and set permissions
RUN mkdir -p /workspace /home/node/.claude /home/node/.local/bin && \
  chown -R node:node /workspace /home/node/.claude /home/node/.local

WORKDIR /workspace

ARG GIT_DELTA_VERSION=0.18.2
RUN ARCH=$(dpkg --print-architecture) && \
  wget "https://github.com/dandavison/delta/releases/download/${GIT_DELTA_VERSION}/git-delta_${GIT_DELTA_VERSION}_${ARCH}.deb" && \
  sudo dpkg -i "git-delta_${GIT_DELTA_VERSION}_${ARCH}.deb" && \
  rm "git-delta_${GIT_DELTA_VERSION}_${ARCH}.deb"

# --- Install Miniforge3 ---
RUN wget "https://github.com/conda-forge/miniforge/releases/latest/download/Miniforge3-Linux-$(uname -m).sh" -O /tmp/miniforge.sh && \
  bash /tmp/miniforge.sh -b -p /opt/miniforge3 && \
  rm /tmp/miniforge.sh && \
  chown -R $USERNAME:$USERNAME /opt/miniforge3

# Add Conda to the system path
ENV PATH=/opt/miniforge3/bin:$PATH

# Set up non-root user
USER node

# npm global packages (still needed for MCP servers and other tooling)
ENV NPM_CONFIG_PREFIX=/usr/local/share/npm-global
ENV PATH=$PATH:/usr/local/share/npm-global/bin

# Native Claude Code binary location
ENV PATH=/home/node/.local/bin:$PATH

# Set the default shell to zsh rather than sh
ENV SHELL=/bin/zsh

# Set the default editor and visual
ENV EDITOR="emacs -nw"
ENV VISUAL="emacs -nw"

# Default powerline10k theme
ARG ZSH_IN_DOCKER_VERSION=1.2.0
RUN sh -c "$(wget -O- https://github.com/deluan/zsh-in-docker/releases/download/v${ZSH_IN_DOCKER_VERSION}/zsh-in-docker.sh)" -- \
  -p git \
  -p fzf \
  -a "source /usr/share/doc/fzf/examples/key-bindings.zsh" \
  -a "source /usr/share/doc/fzf/examples/completion.zsh" \
  -a "export PROMPT_COMMAND='history -a' && export HISTFILE=/commandhistory/.bash_history" \
  -x

# Initialize Conda for both bash and zsh AFTER zsh-in-docker has created the base .zshrc
RUN conda init bash && conda init zsh
RUN conda config --set env_prompt '({default_env}) '

# Install Claude Code using the native installer (replaces deprecated npm method).
# The binary is placed at ~/.local/bin/claude and auto-updates at runtime.
# To pin a specific version: bash -s <VERSION>
RUN curl -fsSL --retry 8 --retry-delay 15 --retry-all-errors https://claude.ai/install.sh | bash

# Belt-and-suspenders: neutralize SSH agent forwarding in shell rc files.
# VS Code injects SSH_AUTH_SOCK after containerEnv is applied, so we unset it
# in every shell init path. GIT_SSH_COMMAND=/bin/false is the real kill switch.
RUN echo 'unset SSH_AUTH_SOCK' >> /home/node/.bashrc && \
  echo 'export GIT_SSH_COMMAND=/bin/false' >> /home/node/.bashrc && \
  echo 'unset SSH_AUTH_SOCK' >> /home/node/.zshrc && \
  echo 'export GIT_SSH_COMMAND=/bin/false' >> /home/node/.zshrc

# --- Install gitleaks (SPEC-SEC §12.5 secret scanner) ---
ARG GITLEAKS_VERSION=8.21.2
RUN ARCH=$(dpkg --print-architecture) && \
  if [ "$ARCH" = "arm64" ]; then GL_ARCH="arm64"; else GL_ARCH="x64"; fi && \
  curl -sSfL "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_${GL_ARCH}.tar.gz" -o /tmp/gitleaks.tar.gz && \
  tar xzf /tmp/gitleaks.tar.gz -C /tmp gitleaks && \
  mv /tmp/gitleaks /home/node/.local/bin/gitleaks && \
  chmod +x /home/node/.local/bin/gitleaks && \
  rm /tmp/gitleaks.tar.gz

# Copy and set up firewall script
COPY init-firewall.sh /usr/local/bin/
USER root
RUN chmod +x /usr/local/bin/init-firewall.sh && \
  echo "node ALL=(root) NOPASSWD: /usr/local/bin/init-firewall.sh" > /etc/sudoers.d/node-firewall && \
  chmod 0440 /etc/sudoers.d/node-firewall
USER node
