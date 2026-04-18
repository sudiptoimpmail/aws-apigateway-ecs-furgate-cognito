# POC 3 — API Gateway + Cognito (Standalone)

Self-contained POC. No dependencies on earlier POCs.

## What you'll learn
- Putting API Gateway in front of services for auth + throttling
- Making ALB private so only API GW can reach it
- Cognito User Pools for JWT auth
- VPC Link tunnelling

## Quick start

```bash
# 1. Deploy
terraform init
terraform apply

# 2. Save outputs
export AWS_REGION=us-east-2
export API_URL=$(terraform output -raw api_url)
export ECR_URL=$(terraform output -raw ecr_url)
export CLUSTER=$(terraform output -raw cluster_name)
export POOL_ID=$(terraform output -raw cognito_pool_id)
export CLIENT_ID=$(terraform output -raw cognito_client_id)

# 3. Build + push container
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
aws ecr get-login-password --region $AWS_REGION | \
  docker login --username AWS --password-stdin \
  $ACCOUNT.dkr.ecr.$AWS_REGION.amazonaws.com

cd services/hello
docker build --platform linux/amd64 -t hello:latest .
docker tag hello:latest $ECR_URL:latest
docker push $ECR_URL:latest
cd ../..

aws ecs update-service --cluster $CLUSTER --service hello \
  --force-new-deployment --region $AWS_REGION
aws ecs wait services-stable --cluster $CLUSTER \
  --services hello --region $AWS_REGION

# 4. Create test user
aws cognito-idp sign-up --client-id $CLIENT_ID \
  --username test@example.com --password Test1234! --region $AWS_REGION
aws cognito-idp admin-confirm-sign-up --user-pool-id $POOL_ID \
  --username test@example.com --region $AWS_REGION

# 5. Get JWT
export TOKEN=$(aws cognito-idp initiate-auth --client-id $CLIENT_ID \
  --auth-flow USER_PASSWORD_AUTH \
  --auth-parameters USERNAME=test@example.com,PASSWORD=Test1234! \
  --region $AWS_REGION \
  --query 'AuthenticationResult.AccessToken' --output text)

# 6. Test
curl $API_URL/health                                   # 200 (public)
curl -i $API_URL/hello                                 # 401 (no token)
curl -H "Authorization: Bearer $TOKEN" $API_URL/hello  # 200

# 7. Destroy when done
terraform destroy
```

## Cost
~$0.25/hr running idle. ~$0.50 for a 2hr learning session.

Main driver: NAT Gateway ($0.045/hr flat).

## See also
`poc3-api-gateway.html` for the full walkthrough with theory, diagrams, and simulations.
