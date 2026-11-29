FROM node:24-bookworm

# --- OS dependencies (expensive: ~14 min of apt/LibreOffice on the server).
# Placed FIRST so the per-deployment GIT_SHA change below can never
# invalidate this layer (root cause of run #12's 30-minute SSH timeout:
# ARG/ENV GIT_SHA used to sit above these layers, so every deploy's new SHA
# forced a full apt + pip + npm rebuild).
RUN apt-get update && apt-get install -y \
    libreoffice \
    libreoffice-writer \
    libreoffice-calc \
    libreoffice-impress \
    libreoffice-draw \
    fonts-liberation \
    fonts-dejavu-core \
    ghostscript \
    python3 \
    python3-pip \
    && rm -rf /var/lib/apt/lists/*

# --- Python dependencies (expensive; cached across deployments) ---
# Debian 12 marks the system interpreter externally managed (PEP 668);
# --break-system-packages is required to install the runtime libraries.
RUN pip3 install --no-cache-dir --break-system-packages pdf2docx PyMuPDF==1.24.3 python-docx

WORKDIR /app

COPY package*.json ./
RUN npm ci --omit=dev

COPY . .

RUN mkdir -p /tmp/uploads

# --- Deployed Git SHA: deliberately the LAST variable layers. ---------------
# Every deployment passes a fresh --build-arg GIT_SHA; because ARG/ENV now sit
# AFTER apt, pip, npm and the app copy, a SHA change invalidates only this ENV
# instruction (instant) instead of every expensive layer below it.
ARG GIT_SHA=unknown
ENV GIT_SHA=${GIT_SHA}

EXPOSE 3000

CMD ["node", "server.js"]
