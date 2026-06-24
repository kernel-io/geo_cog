import Config

# Global Req options for all GeoCog HTTP requests (header fetch, tile fetch, and
# STAC fetches). Merged under per-open and per-call :req_options (later wins).
# Anything Req understands works here — see GeoCog.ReqClient.
#
# AWS SigV4 auth for a private S3 bucket:
#
#     config :geo_cog, req_options: [
#       aws_sigv4: [
#         access_key_id: System.get_env("AWS_ACCESS_KEY_ID"),
#         secret_access_key: System.get_env("AWS_SECRET_ACCESS_KEY"),
#         service: "s3",
#         region: "ap-southeast-2"
#       ]
#     ]
#
# Swap the transport (custom Finch pool, or a test plug):
#
#     config :geo_cog, req_options: [finch: MyApp.Finch]
#
# config :geo_cog, req_options: []

# Cache TTL for opened COG headers / STAC indexes (default: 1 day).
#
# config :geo_cog, cache_ttl_ms: 24 * 60 * 60 * 1000
