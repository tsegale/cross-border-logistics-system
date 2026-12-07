# The zone as an Amazon SES identity (ADR 0065): Alertmanager's alerts and notification-service's emails go out from
# addresses under it, signed with Easy DKIM, whose three CNAME records SES checks in this zone. Out of the SES sandbox
# only once AWS grants production access (docs/deployment.md); in it, mail reaches verified recipients only.
resource "aws_sesv2_email_identity" "zone" {
  email_identity = var.zone_name
}

resource "aws_route53_record" "dkim" {
  count   = 3
  zone_id = aws_route53_zone.this.zone_id
  name    = "${aws_sesv2_email_identity.zone.dkim_signing_attributes[0].tokens[count.index]}._domainkey.${var.zone_name}"
  type    = "CNAME"
  ttl     = 1800
  records = ["${aws_sesv2_email_identity.zone.dkim_signing_attributes[0].tokens[count.index]}.dkim.amazonses.com"]
}
