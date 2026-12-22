# Brain Tasks: Containerized React Application on Amazon EKS

## 1. Executive Summary

Brain Tasks is a single-page React task manager, supplied as a pre-built production bundle (`dist/`). This repository packages it with Nginx on port 3000, stores the image in Amazon ECR and runs it on Amazon EKS (`brain-tasks-cluster`, `us-east-1`) behind an AWS load balancer. AWS CodeBuild is configured for continuous integration.

The application was verified live through the load balancer. Automated deployment through CodePipeline is not complete (see [Status and Limitations](#7-status-and-limitations)).

## 2. Architecture

```text
Build path
  GitHub --> CodeBuild --> Amazon ECR (brain-tasks-app)
                 |
                 +--> artifacts: imagedefinitions.json, deployment.yaml, service.yaml
                          |
                          x  CodePipeline EKS deploy stage (not completed)

Deploy path
  kubectl apply --> EKS (brain-tasks-cluster) <-- image pull from ECR

Request path
  User --HTTP :80--> Load Balancer --> NodePort --> Service --> Pods (Nginx :3000)
```

## 3. Prerequisites and Environment Setup

- AWS CLI v2, Docker and `kubectl`
- A dedicated IAM user profile (`capstone`) with permission to manage ECR and EKS
- An EKS access entry granting that identity access to the cluster
- A CodeBuild project with privileged mode enabled and a service role allowed to push to ECR

```bash
aws configure --profile capstone
aws sts get-caller-identity --profile capstone
aws eks update-kubeconfig --name brain-tasks-cluster --region us-east-1 --profile capstone
```

### Run locally

```bash
docker build -t brain-tasks-app:local .
docker run --rm -p 3000:3000 brain-tasks-app:local
```

Open `http://localhost:3000`.

### Container and web server

The image is based on `nginx:alpine`. `nginx.conf` listens on port 3000, falls back to `index.html` for client-side routes with `try_files`, and caches the hashed files under `/assets/` for one year.

## 4. Build and Deployment Pipeline

| Phase | Actions |
|---|---|
| `pre_build` | Derives the image tag from the commit SHA and logs in to ECR |
| `build` | Builds the image, tagged with the short SHA and `latest` |
| `post_build` | Pushes both tags, pins `deployment.yaml` to the SHA tag and writes `imagedefinitions.json` |

The buildspec produces deployment artifacts but does not apply them to the cluster. That step is intended for a CodePipeline EKS deploy stage.

```yaml
version: 0.2

# Requirements for the CodeBuild project:
#   - Managed image: aws/codebuild/amazonlinux-x86_64-standard:5.0 (or ubuntu standard:7.0)
#   - Privileged mode enabled (needed for docker build)
#   - Service role allowed: ecr:GetAuthorizationToken, ECR push actions on the repo.
#
# Requirements for CodePipeline EKS Deploy stage:
#   - Pipeline service role (or deploy stage role) allowed: eks:DescribeCluster
#     and mapped in the cluster (EKS access entry / aws-auth) to apply Deployments and Services.

env:
  variables:
    AWS_DEFAULT_REGION: "us-east-1"
    AWS_ACCOUNT_ID: "687848809140"
    IMAGE_REPO_NAME: "brain-tasks-app"

phases:
  pre_build:
    commands:
      - REPOSITORY_URI="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_DEFAULT_REGION}.amazonaws.com/${IMAGE_REPO_NAME}"
      - IMAGE_TAG="$(echo "${CODEBUILD_RESOLVED_SOURCE_VERSION}" | cut -c 1-7)"
      - IMAGE_TAG="${IMAGE_TAG:-manual-${CODEBUILD_BUILD_NUMBER}}"
      - echo "Logging in to Amazon ECR"
      - aws ecr get-login-password --region "$AWS_DEFAULT_REGION" | docker login --username AWS --password-stdin "${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_DEFAULT_REGION}.amazonaws.com"

  build:
    commands:
      - echo "Building image ${REPOSITORY_URI}:${IMAGE_TAG}"
      - docker build -t "${REPOSITORY_URI}:${IMAGE_TAG}" -t "${REPOSITORY_URI}:latest" .

  post_build:
    commands:
      - |
        if [ "${CODEBUILD_BUILD_SUCCEEDING}" != "1" ]; then
          echo "Build phase failed; skipping ECR push and artifact generation."
          exit 1
        fi
      - echo "Pushing images to ECR"
      - docker push "${REPOSITORY_URI}:${IMAGE_TAG}"
      - docker push "${REPOSITORY_URI}:latest"
      - echo "Pinning deployment to ${IMAGE_TAG}"
      - sed -i "s|image:.*brain-tasks-app:.*|image: ${REPOSITORY_URI}:${IMAGE_TAG}|" deployment.yaml
      - printf '[{"name":"brain-tasks-container","imageUri":"%s"}]' "${REPOSITORY_URI}:${IMAGE_TAG}" > imagedefinitions.json

artifacts:
  files:
    - imagedefinitions.json
    - deployment.yaml
    - service.yaml
```

### Build logs

CodeBuild (project `Capstone-1`) writes to the CloudWatch log group `/aws/codebuild/Capstone-1`, with one log stream per build run.

### Manual deployment

```bash
kubectl apply -f deployment.yaml -f service.yaml
kubectl rollout status deployment/brain-tasks-deployment
```

## 5. Kubernetes Configuration

- **Replicas:** 2, using the default rolling update strategy.
- **Readiness probe:** `GET /` on port 3000, so traffic reaches only pods that respond.
- **Liveness probe:** `GET /` on port 3000, restarting containers that stop responding.
- **Resources:** requests of 50m CPU and 64Mi memory; limits of 250m CPU and 128Mi memory.
- **Service:** type `LoadBalancer`, forwarding port 80 to container port 3000.

### deployment.yaml

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: brain-tasks-deployment
  labels:
    app: brain-tasks
spec:
  replicas: 2
  selector:
    matchLabels:
      app: brain-tasks
  template:
    metadata:
      labels:
        app: brain-tasks
    spec:
      containers:
        - name: brain-tasks-container
          # Placeholder; buildspec.yml rewrites this to the commit-SHA tag at deploy time
          image: 687848809140.dkr.ecr.us-east-1.amazonaws.com/brain-tasks-app:latest
          imagePullPolicy: Always
          ports:
            - containerPort: 3000
          readinessProbe:
            httpGet:
              path: /
              port: 3000
            initialDelaySeconds: 5
            periodSeconds: 10
          livenessProbe:
            httpGet:
              path: /
              port: 3000
            initialDelaySeconds: 15
            periodSeconds: 20
          resources:
            requests:
              cpu: 50m
              memory: 64Mi
            limits:
              cpu: 250m
              memory: 128Mi
```

### service.yaml

```yaml
apiVersion: v1
kind: Service
metadata:
  name: brain-tasks-service
spec:
  type: LoadBalancer
  selector:
    app: brain-tasks
  ports:
    - protocol: TCP
      port: 80
      targetPort: 3000
```

## 6. Verification and Evidence Log

| Check | Command or method | Result | Evidence |
|---|---|---|---|
| Image build | `docker build -t brain-tasks-app:local .` | Build finished | [01](screenshots/01-local-docker-build.png.png) |
| Local run | Browser, `localhost:3000` | UI rendered | [02](screenshots/02-local-app-running.png.png) |
| Image in ECR | `aws ecr describe-images --repository-name brain-tasks-app` | `v1` image active | [03](screenshots/03-ecr-image-v1.png.png) |
| Worker nodes | `kubectl get nodes` | 2 nodes `Ready` | [04](screenshots/04-eks-nodes-ready.png.png) |
| Service | `kubectl get svc brain-tasks-service` | External hostname, port 80 | [05](screenshots/05-k8s-service-elb.png.png) |
| CodeBuild | Console build history | 2 runs `Succeeded` | [06](screenshots/06-codebuild-history.png.png) |
| CodeBuild logs | `aws logs describe-log-streams --log-group-name "/aws/codebuild/Capstone-1"` | A CloudWatch log stream for each of the 2 runs | [10a](screenshots/10a-cloudwatch-log-groups.png.png) |
| Load balancer | AWS console | Configuration details | [07a](screenshots/07a-elb-details-part1.png.png), [07b](screenshots/07b-elb-details-part2.png.png) |
| Live application | Browser, load balancer hostname | UI rendered | [08](screenshots/08-live-app-elb.png.png) |

## 7. Status and Limitations

**Issue.** While implementing continuous delivery, builds were blocked by `AccountLimitExceededException`: the account's concurrent build limit for the compute tier was 0.

**Impact.** The CodePipeline EKS deployment stage could not be completed within the evaluation window. Releases are not deployed automatically on commit.

**Workaround.** The manifests are applied with `kubectl`, outside the pipeline. The application was verified running on EKS through the load balancer.

**Next steps**

1. Request a CodeBuild concurrency quota increase through Service Quotas or AWS Support.
2. Run a full build and confirm that the SHA-tagged image appears in ECR.
3. Add the CodePipeline EKS deploy stage and its cluster access entry.
4. Serve traffic over HTTPS.
