# Amazon SES: the domain identity notification-service sends from, with Easy DKIM, a custom MAIL FROM
# domain and DMARC. New accounts start in the SES sandbox: request production access (or verify the
# demo inboxes) before the demo.

resource "aws_sesv2_email_identity" "domain" {
  count = var.use_custom_domain ? 1 : 0

  email_identity = var.hosted_zone_name

  dkim_signing_attributes {
    next_signing_key_length = "RSA_2048_BIT"
  }
}

resource "aws_route53_record" "ses_dkim" {
  count = var.use_custom_domain ? 3 : 0

  zone_id = data.aws_route53_zone.public[0].zone_id
  name    = "${aws_sesv2_email_identity.domain[0].dkim_signing_attributes[0].tokens[count.index]}._domainkey.${var.hosted_zone_name}"
  type    = "CNAME"
  ttl     = 600
  records = ["${aws_sesv2_email_identity.domain[0].dkim_signing_attributes[0].tokens[count.index]}.dkim.amazonses.com"]
}

resource "aws_sesv2_email_identity_mail_from_attributes" "domain" {
  count = var.use_custom_domain ? 1 : 0

  email_identity         = aws_sesv2_email_identity.domain[0].email_identity
  mail_from_domain       = "mail.${var.hosted_zone_name}"
  behavior_on_mx_failure = "USE_DEFAULT_VALUE"
}

resource "aws_route53_record" "ses_mail_from_mx" {
  count = var.use_custom_domain ? 1 : 0

  zone_id = data.aws_route53_zone.public[0].zone_id
  name    = "mail.${var.hosted_zone_name}"
  type    = "MX"
  ttl     = 600
  records = ["10 feedback-smtp.${local.region}.amazonses.com"]
}

resource "aws_route53_record" "ses_mail_from_spf" {
  count = var.use_custom_domain ? 1 : 0

  zone_id = data.aws_route53_zone.public[0].zone_id
  name    = "mail.${var.hosted_zone_name}"
  type    = "TXT"
  ttl     = 600
  records = ["v=spf1 include:amazonses.com ~all"]
}

resource "aws_route53_record" "dmarc" {
  count = var.use_custom_domain ? 1 : 0

  zone_id = data.aws_route53_zone.public[0].zone_id
  name    = "_dmarc.${var.hosted_zone_name}"
  type    = "TXT"
  ttl     = 600
  records = ["v=DMARC1; p=quarantine; rua=mailto:${var.alarm_email}"]
}

# Without a custom domain: the OTP sender is an email-address identity, and in the SES sandbox every recipient
# must be verified too. Creating an identity makes AWS send its verification email.
resource "aws_sesv2_email_identity" "sender" {
  count          = var.ses_sender_email != "" ? 1 : 0
  email_identity = var.ses_sender_email
}

resource "aws_sesv2_email_identity" "sandbox_recipient" {
  for_each       = toset([for r in var.ses_sandbox_recipients : r if r != var.ses_sender_email])
  email_identity = each.value
}

locals {
  # Identities parcel-service may send as. In the sandbox SES also authorises against each recipient identity.
  otp_ses_identity_arns = concat(
    aws_sesv2_email_identity.sender[*].arn,
    [for r in aws_sesv2_email_identity.sandbox_recipient : r.arn],
    aws_sesv2_email_identity.domain[*].arn,
  )
}
