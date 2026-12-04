# The AWS Load Balancer Controller's role, through EKS Pod Identity (ADRs 0053, 0057): kube-system/aws-load-balancer-
# controller registers the gateway's pods in the target group OpenTofu owns (module edge), through a
# TargetGroupBinding. Its policy is the project's own docs/install/iam_policy.json at v3.7.1, kept verbatim (policies/),
# so an upgrade is a diff against upstream; the load balancer itself is OpenTofu's, so external-dns is not needed.

data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "load_balancer_controller" {
  name               = "${var.name}-aws-load-balancer-controller"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "load_balancer_controller" {
  name   = "aws-load-balancer-controller-v3.7.1"
  role   = aws_iam_role.load_balancer_controller.id
  policy = file("${path.module}/policies/aws-load-balancer-controller-v3.7.1.json")
}

resource "aws_eks_pod_identity_association" "load_balancer_controller" {
  cluster_name    = var.cluster_name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.load_balancer_controller.arn
}
