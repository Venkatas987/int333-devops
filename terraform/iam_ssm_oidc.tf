# terraform/iam_ssm_oidc.tf
#
# Least-privilege AWS SSM + GitHub Actions OIDC resources for hands-free staging CD
# without opening SSH port 22 to 0.0.0.0/0 or exposing Kubernetes API port 6443.
# Disabled by default (enable_ssm_oidc_cd = false) so existing infrastructure is unchanged
# until IAM permissions and explicit approval are confirmed.

data "aws_caller_identity" "current" {
  count = var.enable_ssm_oidc_cd ? 1 : 0
}

locals {
  github_oidc_provider_arn = var.enable_ssm_oidc_cd ? (
    var.existing_github_oidc_provider_arn != ""
    ? var.existing_github_oidc_provider_arn
    : aws_iam_openid_connect_provider.github[0].arn
  ) : ""
  github_oidc_staging_subs = compact([
    "repo:${var.github_repo}:environment:staging",
    var.github_immutable_sub_prefix != "" ? "${var.github_immutable_sub_prefix}:environment:staging" : "",
  ])
}

# Create GitHub OIDC identity provider only if one does not already exist in the account.
resource "aws_iam_openid_connect_provider" "github" {
  count = var.enable_ssm_oidc_cd && var.existing_github_oidc_provider_arn == "" ? 1 : 0

  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1", "1c58a3a8518e8759bf075b76b750d4f2df264fcd"]
}

# EC2 instance role & profile for devops-proj-staging-app (SSM managed node permissions only).
data "aws_iam_policy_document" "ec2_assume_role" {
  count = var.enable_ssm_oidc_cd ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "app_ssm" {
  count = var.enable_ssm_oidc_cd ? 1 : 0

  name               = "${var.project}-${local.env}-app-ssm-role"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role[0].json
}

resource "aws_iam_role_policy_attachment" "app_ssm_core" {
  count = var.enable_ssm_oidc_cd ? 1 : 0

  role       = aws_iam_role.app_ssm[0].name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "app_ssm" {
  count = var.enable_ssm_oidc_cd ? 1 : 0

  name = "${var.project}-${local.env}-app-ssm-profile"
  role = aws_iam_role.app_ssm[0].name
}

# GitHub Actions OIDC deployment role — strictly restricted to this repository's protected
# 'staging' environment and never trusts pull requests, arbitrary branches, or forks.
data "aws_iam_policy_document" "github_oidc_trust" {
  count = var.enable_ssm_oidc_cd ? 1 : 0

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = local.github_oidc_staging_subs
    }
  }
}

resource "aws_iam_role" "github_cd_ssm" {
  count = var.enable_ssm_oidc_cd ? 1 : 0

  name               = "${var.project}-${local.env}-github-ssm-cd-role"
  assume_role_policy = data.aws_iam_policy_document.github_oidc_trust[0].json
}

# Least-privilege SSM permissions: SendCommand ONLY to the staging app EC2 instance
# using AWS-RunShellScript, plus polling invocation status.
data "aws_iam_policy_document" "github_cd_ssm_policy" {
  count = var.enable_ssm_oidc_cd ? 1 : 0

  statement {
    sid     = "AllowSendCommandToStagingAppOnly"
    effect  = "Allow"
    actions = ["ssm:SendCommand"]
    resources = [
      "arn:aws:ssm:${var.region}::document/AWS-RunShellScript",
      module.app.arn,
    ]
  }

  statement {
    sid     = "AllowPollSsmCommandStatus"
    effect  = "Allow"
    actions = ["ssm:GetCommandInvocation", "ssm:ListCommandInvocations"]
    resources = [
      "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current[0].account_id}:*",
    ]
  }
}

resource "aws_iam_role_policy" "github_cd_ssm" {
  count = var.enable_ssm_oidc_cd ? 1 : 0

  name   = "${var.project}-${local.env}-github-ssm-cd-policy"
  role   = aws_iam_role.github_cd_ssm[0].id
  policy = data.aws_iam_policy_document.github_cd_ssm_policy[0].json
}
