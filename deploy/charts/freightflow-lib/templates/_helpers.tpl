{{/* Labels every object of a service carries; the selector is the stable subset. */}}
{{- define "freightflow.labels" -}}
app.kubernetes.io/name: {{ .Values.name }}
app.kubernetes.io/part-of: freightflow
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Values.image.tag | default "digest" | quote }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version }}
{{- end }}

{{- define "freightflow.selector" -}}
app.kubernetes.io/name: {{ .Values.name }}
app.kubernetes.io/part-of: freightflow
{{- end }}

{{/* Images by digest, never by tag alone (ADR 0043, section 2's promotion by digest). */}}
{{- define "freightflow.image" -}}
{{- if not .Values.image.digest }}{{ fail (printf "%s: image.digest is required" .Values.name) }}{{ end -}}
{{ .Values.image.repository }}@{{ .Values.image.digest }}
{{- end }}

{{/* Pod security as compose's x-hardened (ADR 0041) and Pod Security Standards restricted. */}}
{{- define "freightflow.podSecurityContext" -}}
runAsNonRoot: true
runAsUser: {{ .Values.securityContext.uid }}
runAsGroup: {{ .Values.securityContext.gid }}
fsGroup: {{ .Values.securityContext.gid }}
seccompProfile:
  type: RuntimeDefault
{{- end }}

{{- define "freightflow.containerSecurityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
runAsNonRoot: true
capabilities:
  drop: ["ALL"]
{{- end }}

{{/* The certificate's files as the services read them on the laptop: /tls/cert.pem, key.pem, ca.pem (ADR 0039). */}}
{{- define "freightflow.tlsVolume" -}}
- name: tls
  secret:
    secretName: {{ .Values.name }}-tls
    defaultMode: 0440
    items:
      - key: tls.crt
        path: cert.pem
      - key: tls.key
        path: key.pem
      - key: ca.crt
        path: ca.pem
{{- end }}

{{/* Secrets as files under /run/secrets, the services' config tree (ADR 0019), one projected volume. */}}
{{- define "freightflow.secretsVolume" -}}
- name: secrets
  projected:
    defaultMode: 0440
    sources:
    {{- range . }}
      - secret:
          name: {{ .secret }}
          items:
            - key: {{ .key }}
              path: {{ .file }}
    {{- end }}
{{- end }}
