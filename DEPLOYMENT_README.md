# Enterprise Agentic RAG – ECS deployment package

## Source inspection and critical state result

The uploaded application has a FastAPI backend (`app.main:app`), primary Streamlit UI (`ui/app.py`), evaluation Streamlit UI (`evals/app.py`), LiteLLM gateway, Neon PostgreSQL agent memory, Qdrant, Upstash Redis, Jina and observability integrations.

Source-specific findings: FastAPI health is `/health` and readiness is `/ready`; FastAPI listens on port 8080 in the supplied Compose setup. The old Terraform expected port 8000 and `/api/v1/health`, which would fail health checks. Evaluation code contained localhost API URLs; these now use `BACKEND_URL`. The LiteLLM master-key hardcoded default was removed and is now required from environment.

**Terraform state finding:** current `terraform.tfstate` contains zero resources and no outputs. The backup state contains two ECR repository resources, but it is not the current state. If the current state is complete, Terraform currently tracks no infrastructure. The supplied `main.tf` declares VPC, ALB, ECS, IAM and RDS resources; applying it with the empty state would plan to create them, not reuse them. Do not apply until you have reviewed the plan and confirmed that those resources do not already exist outside this state.

## Docker images

Build from repository root:

```bash
docker build -f Dockerfile.backend -t enterprise-rag-api:local .
docker build -f Dockerfile.ui -t enterprise-rag-ui:local .
docker build -f Dockerfile.evals -t enterprise-rag-evals:local .
```

LiteLLM should use the vendor image `ghcr.io/berriai/litellm`, pinned to a tested version/digest for production, with `litellm_config.yaml` mounted at `/app/config.yaml`. The separate `Dockerfile.litellm` is included as an optional build wrapper.

## ECS architecture to provision

Four Fargate services: API (8080), primary UI (8501), evaluation UI (8502), LiteLLM (4000). LiteLLM must be private. Configure ECS Service Connect or Cloud Map private DNS with service names `api` and `litellm`; the task definition templates currently use those names. Permit only internal ECS task-to-task ingress on 8080/4000/8501/8502. The supplied Terraform base does not yet define Service Connect, these four services, or all four ECR repositories.

ALB routing must reflect the actual app: primary UI `/`; backend routes `/query`, `/query/status/*`, `/health`, `/ready`, `/graph`; evaluation UI should use a separate host/path and target group. Do not rely on `/api/v1/health`.

## Neon and Secrets Manager

Do not provision RDS. Remove `aws_db_instance`, `aws_db_subnet_group`, `random_password.db`, database security group ingress that only served RDS, RDS dependencies, and RDS output from the Terraform baseline. Store the existing Neon connection string as `NEON_DB_URL`. Keep `DIRECT_LLMLITE_URL` separate; it is only for LiteLLM's optional proxy database and is not the LangGraph Neon memory URL unless intentionally configured that way.

Create one Secrets Manager JSON secret with keys referenced by task definitions: `NEON_DB_URL`, `JINA_API_KEY`, `QDRANT_URL`, `QDRANT_API_KEY`, `UPSTASH_REDIS_REST_URL`, `UPSTASH_REDIS_REST_TOKEN`, `LITELLM_MASTER_KEY`, `RAG_API_KEY`, `LOGFIRE_TOKEN`, `LANGSMITH_API_KEY`, `AICREDITS_API_KEY`, `AICREDITS_BASE_URL`. Add any other required values from `app/config.py` and `litellm_config.yaml`. ECS task execution role requires `secretsmanager:GetSecretValue` on that secret and `kms:Decrypt` if customer-managed KMS encryption is used.

## GitHub Actions configuration

The included CI runs Ruff and pytest. The deployment workflow uses GitHub OIDC, not static AWS access keys, and builds/pushes four images. It intentionally stops before task-definition registration: the Terraform outputs and ECS service/task-definition names must be finalized first, and the task definition templates contain placeholder ARNs/URIs. Complete the deploy step only after those real values exist.

Required GitHub variables: `AWS_REGION`, `ECS_CLUSTER`, `ECR_API`, `ECR_UI`, `ECR_EVALS`, `ECR_LITELLM`. Required secrets: `AWS_ROLE_ARN`, plus any task execution/task role ARNs and application secret ARN needed by your chosen deployment renderer. OIDC trust must scope the repository and deployment branch.

## Safe Terraform procedure

1. Back up the current empty state and retain the backup state separately.
2. Inspect AWS directly to determine whether any resources declared in `main.tf` already exist. The state alone cannot prove that no out-of-band resources exist.
3. Decide whether to restore the backup state (which tracks two ECR repos) or start a new state. Never copy backup state over current state without checking resource IDs and AWS reality.
4. Modify Terraform to remove RDS and add the four-service ECS architecture, service discovery, listener routing, logs, ECR repositories and secret injection. Preserve IAM policies only after verifying the actual roles/policies exist; the current empty state cannot establish that.
5. Run `terraform fmt -recursive`, `terraform init`, `terraform validate`, then `terraform plan -out=tfplan`. Review every create/update/destroy action.
6. Do not apply if the plan proposes duplicate VPCs, ALBs, IAM roles or ECR repositories. Import existing resources only after verifying their exact AWS IDs.

## Verification

- API `GET /health` -> 200; `/ready` performs dependency checks and may return 503 if any external service is unhealthy.
- Streamlit health: `/_stcore/health` on 8501 and 8502.
- LiteLLM liveness: `/health/liveliness` on 4000.
- Verify task logs, ECS stopped reasons, target health, Neon SSL connection, Qdrant, Upstash and model alias routing. Keep evaluation desired count at zero outside evaluation windows if cost matters.

## Credential hygiene

The uploaded `.env` and `terraform.tfvars` contain live credentials and are intentionally excluded from this package. Treat all credentials in those files as exposed: rotate provider keys, Neon credentials, Redis token, Qdrant/Jina credentials, UI credentials and gateway/API keys. Do not commit `.env`, `.tfvars`, state files, or rendered secret-bearing task definitions.

## Terraform resource cleanup

Removed from the original Terraform configuration: AWS RDS PostgreSQL, its DB subnet group, private DB-only subnets, RDS-only security group, generated random DB password, `random` provider, RDS-specific variables/output, and Terraform-managed secret version containing DB credentials. The project uses the existing Neon PostgreSQL database through `NEON_DB_URL` in Secrets Manager.

Retained the VPC/public subnet/Internet Gateway/routing/ALB/ECS networking pattern and the ECS execution/task role pattern. Added four ECR repositories, four ECS services/task definitions, Cloud Map private service discovery, and private-only LiteLLM. The evaluation service starts with desired count zero. Secret values must be populated separately in Secrets Manager; they are intentionally not written into Terraform state.

**State warning:** the current uploaded `terraform.tfstate` has zero resources. Terraform therefore plans this configuration as a new stack. The backup state contains two old ECR repositories, but should not be restored blindly. Check actual AWS resources and import any existing resources deliberately before applying. Review the complete `terraform plan`; do not apply if it would duplicate or replace resources you need to retain.

The ECS task definitions initially use placeholder containers. The CI/CD workflow must deploy the real application image revisions. Verify task-definition container names/ports and Streamlit routing before production traffic. LiteLLM is not exposed through the public ALB.
