FROM crystallang/crystal:1.22.3-alpine

WORKDIR /app

# Add LLVM and static build dependencies.
RUN apk add --update --no-cache --force-overwrite \
      llvm-dev llvm-static g++ libxml2-static zstd-static make

# Build marmennill.
COPY . /app/

RUN git clone -b 1.22.3 --depth=1 https://github.com/crystal-lang/crystal \
      && make -C crystal llvm_ext \
      && CRYSTAL_PATH=crystal/src:lib shards build marmennill \
      --no-debug --progress --stats --production --static --release \
      --ignore-crystal-version \
      && rm -rf crystal
