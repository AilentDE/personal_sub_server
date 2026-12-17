#!/usr/bin/env bash
set -euo pipefail

stage=${1:?Specify dev or production}
case "$stage" in
  dev) function_name=$DEV_FUNCTION ;;
  production) function_name=$PROD_FUNCTION ;;
  *) exit 1 ;;
esac

: "${IMAGE:?Missing release digest}"
target=$(aws lambda get-function --function-name "$function_name" \
  --query '[Configuration.Architectures[0],Configuration.RevisionId,Code.ResolvedImageUri]' --output text)
read -r arch revision previous <<< "$target"
if [[ "$arch:$PLATFORM" != x86_64:linux/amd64 && "$arch:$PLATFORM" != arm64:linux/arm64 ]]; then
  echo "Incompatible Lambda architecture: $arch for $PLATFORM" >&2
  exit 1
fi
if [[ "$previous" != *@sha256:* ]]; then
  echo "Expected an image-based Lambda function." >&2
  exit 1
fi

if [[ "$stage" == production ]]; then
  tested=$(aws lambda get-function --function-name "$DEV_FUNCTION" --query Code.ResolvedImageUri --output text)
  if [[ "$tested" != "$IMAGE" ]]; then
    echo "Dev no longer runs the approved image." >&2
    exit 1
  fi
fi

printf '### %s %s\nPrevious image: `%s`\n\n' "$stage" "$VERSION" "$previous" >> "$GITHUB_STEP_SUMMARY"
if [[ "$previous" != "$IMAGE" ]]; then
  aws lambda update-function-code --function-name "$function_name" --image-uri "$IMAGE" \
    --revision-id "$revision" --query FunctionName --output text
fi
aws lambda wait function-updated-v2 --function-name "$function_name"
actual=$(aws lambda get-function --function-name "$function_name" --query Code.ResolvedImageUri --output text)
if [[ "$actual" != "$IMAGE" ]]; then
  echo "Unexpected image on $function_name" >&2
  exit 1
fi
printf 'Verified image: `%s`\n' "$actual" >> "$GITHUB_STEP_SUMMARY"

if [[ "$stage" == dev ]]; then
  response="$RUNNER_TEMP/dev-response.json"
  aws lambda invoke --function-name "$function_name" --cli-binary-format raw-in-base64-out \
    --payload '{"version":"2.0","rawPath":"/","rawQueryString":"","headers":{"host":"localhost"},"requestContext":{"http":{"method":"GET","path":"/","sourceIp":"127.0.0.1","protocol":"HTTP/1.1"}}}' \
    "$response" --query FunctionError --output text
  if ! jq -e '.statusCode == 200 and (.body | fromjson | .Hello == "World")' "$response" >/dev/null; then
    echo "Dev GET / failed. Check the Lambda logs." >&2
    exit 1
  fi
  echo "Dev GET / passed. Test the application before approving production." >> "$GITHUB_STEP_SUMMARY"
fi
