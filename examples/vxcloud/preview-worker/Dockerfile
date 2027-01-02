FROM node:22-bookworm-slim@sha256:c88745c2d38bc82ba20d2bdfdb18423b1d2b8968dbcfc6dbae140044ed14b31e
WORKDIR /opt/vx/preview-worker
COPY preview-worker/package.json preview-worker/package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund && node -e "require('miniprogram-ci')" && npm cache clean --force
COPY preview-worker/build.mjs preview-worker/source.mjs ./
COPY cli/preview-build.mjs cli/preview-session.mjs /opt/vx/cli/
WORKDIR /tmp
USER node
ENV HOME=/tmp
ENTRYPOINT ["node","/opt/vx/preview-worker/build.mjs"]
