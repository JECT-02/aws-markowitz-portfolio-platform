# Non-secret values for the dev environment. Secrets are NEVER stored here
# (AGENTS.md section 11.1): Alpaca credentials live in SSM SecureStrings
# (placeholders are created by the data module; set their real values once
# via console or `aws ssm put-parameter --overwrite`).
env = "dev"

# Digests as registered in ECR (tag `latest` = plain linux/amd64 manifest,
# without BuildKit attestation manifests, which Lambda rejects).
image_digests = {
  ingest    = "sha256:0abe1c5b83c6758450c8a2e77243b278a5fcd5d60496b0562443bcba1bb8a6d5"
  clean     = "sha256:0916807d3b210cb3f1e0e412b1f439976663ce8a826c95978c8f4198c02f99c8"
  optimizer = "sha256:86da189cb8b42c755a5dbef7b3547e9221bfbd8a6fd9f8f19fcdf8bc64f460f9"
  monitor   = "sha256:b70f624ba981c3119945e80fe8eb43d10f6dfa66868b2973277f7a0749ee6595"
  backtest  = "sha256:c985d67b2cd52733869461cbbb7cfb55e99d8a65c04b6ca9be90f750ff36ad8b"
  reader    = "sha256:d0f7abc00e3c511817dc9fa33c0075119e214ef58de8fac2826a5811246a9305"
  executor  = "sha256:335ed5925ee767e313b28dd5bc143882f69693bd388830c0ded527868d5d1884"
}

cognito_domain_prefix = "portfolio-markowitz-dev-ject"

spa_allowed_origin = "https://d1iwsj5wscim2u.cloudfront.net"
