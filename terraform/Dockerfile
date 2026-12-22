FROM hashicorp/terraform:1.17.3

# curl for the Telegram message of retry-apply.sh
RUN apk add --no-cache bash curl

# ssh needs a user for its uid. Same uid as in compose.yml.
RUN adduser -D -u 1000 terraform

# The base image starts terraform itself. Here you get a shell.
ENTRYPOINT []
CMD ["bash"]
