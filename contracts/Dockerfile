# The keeper, as a long-running service: ordinary flow, arbitrage, curation and period settling on the
# live Unichain Sepolia deployment, so the market and the curators' records keep moving between visits.
#
# Built and run by Railway from contracts/ (Railway detects this Dockerfile). Keys are service variables, never files:
#   FLOW_KEY, ARB_KEY, CURATOR_KEYS (space-separated), and optionally KEEPER_RPC_URL,
#   FLOW_EVERY, ARB_EVERY, CURATE_EVERY. See script/demo/keeper.sh.
FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates git bash gawk \
 && rm -rf /var/lib/apt/lists/*

# The same Foundry release the repository is built and tested with.
ENV PATH="/root/.foundry/bin:${PATH}"
RUN curl -sSL https://foundry.paradigm.xyz | bash && foundryup -i v1.5.1

WORKDIR /keeper
COPY . .

# Compile once at build time, so each keeper step starts at once instead of compiling.
RUN forge build --skip test

CMD ["bash", "script/demo/keeper.sh"]
