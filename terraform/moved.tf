# Resources that became conditional on var.use_custom_domain keep their state addresses.
moved {
  from = aws_acm_certificate.app
  to   = aws_acm_certificate.app[0]
}

moved {
  from = aws_acm_certificate.api
  to   = aws_acm_certificate.api[0]
}

moved {
  from = aws_acm_certificate_validation.app
  to   = aws_acm_certificate_validation.app[0]
}

moved {
  from = aws_acm_certificate_validation.api
  to   = aws_acm_certificate_validation.api[0]
}

moved {
  from = aws_sesv2_email_identity.domain
  to   = aws_sesv2_email_identity.domain[0]
}

moved {
  from = aws_sesv2_email_identity_mail_from_attributes.domain
  to   = aws_sesv2_email_identity_mail_from_attributes.domain[0]
}

moved {
  from = aws_route53_record.ses_mail_from_mx
  to   = aws_route53_record.ses_mail_from_mx[0]
}

moved {
  from = aws_route53_record.ses_mail_from_spf
  to   = aws_route53_record.ses_mail_from_spf[0]
}

moved {
  from = aws_route53_record.dmarc
  to   = aws_route53_record.dmarc[0]
}

moved {
  from = module.external_dns_pod_identity
  to   = module.external_dns_pod_identity[0]
}

moved {
  from = module.aurora
  to   = module.aurora[0]
}

moved {
  from = aws_rds_cluster_parameter_group.aurora
  to   = aws_rds_cluster_parameter_group.aurora[0]
}
