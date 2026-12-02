output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  value = aws_eks_cluster.this.endpoint
}

output "cluster_ca" {
  value = aws_eks_cluster.this.certificate_authority[0].data
}

output "cluster_security_group_id" {
  description = "The security group EKS manages for the control plane and nodes; data stores allow it in."
  value       = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
}

output "node_role_name" {
  description = "For Karpenter's EC2NodeClass (spec.role)."
  value       = aws_iam_role.node.name
}

output "karpenter_queue_name" {
  description = "For Karpenter's settings.interruptionQueue."
  value       = aws_sqs_queue.karpenter.name
}

output "pod_identity_trust_policy" {
  description = "The trust policy of every role a pod assumes through EKS Pod Identity."
  value       = data.aws_iam_policy_document.pod_identity_trust.json
}
