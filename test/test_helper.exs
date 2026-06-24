# Network/file-backed tests are excluded by default. Run them explicitly with:
#   mix test --include integration   # local file vs GDAL oracle
#   mix test --include external      # live LINZ S3 bucket
ExUnit.start(exclude: [:integration, :external])
