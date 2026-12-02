# Placeholder values for the required variables, so Infracost can evaluate the root without the owner's tfvars. They
# change no price.
owner              = "freightflow-platform"
monthly_budget_usd = 400
budget_emails      = ["estimate@example.com"]
cluster_admin_arns = ["arn:aws:iam::111122223333:role/freightflow-ci-apply"]
