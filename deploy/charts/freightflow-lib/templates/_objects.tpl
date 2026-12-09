{{/* Everything a service's chart renders: its templates/all.yaml is one include of this. */}}
{{- define "freightflow.all" -}}
{{ include "freightflow.serviceAccount" . }}
---
{{ include "freightflow.service" . }}
---
{{ include "freightflow.certificate" . }}
---
{{ include "freightflow.deployment" . }}
---
{{ include "freightflow.pdb" . }}
{{- if .Values.autoscaling.enabled }}
---
{{ include "freightflow.hpa" . }}
{{- end }}
{{- if .Values.keda.enabled }}
---
{{ include "freightflow.keda" . }}
{{- end }}
---
{{ include "freightflow.networkPolicy" . }}
{{- if .Values.migrate.enabled }}
---
{{ include "freightflow.migrateJob" . }}
{{- end }}
{{- end }}

{{/* The service account and the certificate come first (wave -2): the migrate Job (wave -1) runs as the one and
     mounts the other. */}}
{{- define "freightflow.serviceAccount" -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
automountServiceAccountToken: false
{{- end }}

{{- define "freightflow.service" -}}
apiVersion: v1
kind: Service
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
spec:
  selector:
    {{- include "freightflow.selector" . | nindent 4 }}
  ports:
    - name: https
      port: {{ .Values.port }}
      targetPort: https
      protocol: TCP
    {{- with .Values.managementPort }}
    - name: management
      port: {{ . }}
      targetPort: management
      protocol: TCP
    {{- end }}
{{- end }}

{{/* A certificate from the cluster's internal CA (cert-manager, ADR 0058): the identity as common name and first DNS
     name, as infra/tls/identities.conf issues it on the laptop; 24 h, renewed at two thirds, a new key each time. */}}
{{- define "freightflow.certificate" -}}
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
spec:
  secretName: {{ .Values.name }}-tls
  commonName: {{ .Values.name }}
  dnsNames:
    - {{ .Values.name }}
    - {{ .Values.name }}.{{ .Release.Namespace }}.svc
    - {{ .Values.name }}.{{ .Release.Namespace }}.svc.cluster.local
    - localhost
  ipAddresses:
    - 127.0.0.1
  duration: 24h
  renewBefore: 8h
  privateKey:
    algorithm: ECDSA
    size: 256
    rotationPolicy: Always
  usages:
    - server auth
    - client auth
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: {{ .Values.tls.issuer }}
{{- end }}

{{- define "freightflow.pdb" -}}
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
spec:
  maxUnavailable: 1
  unhealthyPodEvictionPolicy: AlwaysAllow
  # Not the migrate Job's pods, which share the selector (for the network policy): a Job has no scale subresource,
  # so a budget that matched them could not count its expected pods and would refuse every eviction, every drain.
  selector:
    matchLabels:
      {{- include "freightflow.selector" . | nindent 6 }}
    matchExpressions:
      - { key: app.kubernetes.io/component, operator: NotIn, values: [migrate] }
{{- end }}

{{- define "freightflow.hpa" -}}
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: {{ .Values.name }}
  minReplicas: {{ .Values.autoscaling.minReplicas }}
  maxReplicas: {{ .Values.autoscaling.maxReplicas }}
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: {{ .Values.autoscaling.cpuPercent }}
  behavior:
    scaleDown:
      stabilizationWindowSeconds: 300
{{- end }}

{{/* Default deny is the namespace's (freightflow-platform); this lets in only the callers named in values, and out
     only to DNS and the destinations named in values: `ingress` and `egress` are the service's own flows, the
     environment adds `extraIngress` and `extraEgress` (its database, Keycloak, the load balancer). */}}
{{- define "freightflow.networkPolicy" -}}
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
spec:
  podSelector:
    matchLabels:
      {{- include "freightflow.selector" . | nindent 6 }}
  policyTypes: ["Ingress", "Egress"]
  ingress:
    {{- range concat .Values.networkPolicy.ingress (.Values.networkPolicy.extraIngress | default list) }}
    - from:
        {{- toYaml .from | nindent 8 }}
      ports:
        {{- toYaml .ports | nindent 8 }}
    {{- end }}
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: kube-system
          podSelector:
            matchLabels:
              k8s-app: kube-dns
      ports:
        - { port: 53, protocol: UDP }
        - { port: 53, protocol: TCP }
    {{- range concat .Values.networkPolicy.egress (.Values.networkPolicy.extraEgress | default list) }}
    - to:
        {{- toYaml .to | nindent 8 }}
      ports:
        {{- toYaml .ports | nindent 8 }}
    {{- end }}
{{- end }}

{{/* The image's migrate mode as a Job before each rollout (ADR 0048): Flyway as the owner, then it exits. Argo CD
     runs it as a Sync hook in wave -1, after the certificate and before the Deployment, and recreates it on each
     sync (on kind as on AWS: CI deploys through Argo CD too); the owner's password is
     mounted here and never in the service's pods (check_hardening.py's rule, kept on Kubernetes). */}}
{{- define "freightflow.migrateJob" -}}
apiVersion: batch/v1
kind: Job
metadata:
  name: {{ .Values.name }}-migrate
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
    app.kubernetes.io/component: migrate
  annotations:
    argocd.argoproj.io/sync-wave: "-1"
    argocd.argoproj.io/hook: Sync
    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
spec:
  backoffLimit: 3
  activeDeadlineSeconds: 600
  ttlSecondsAfterFinished: 86400
  template:
    metadata:
      labels:
        {{- include "freightflow.selector" . | nindent 8 }}
        app.kubernetes.io/component: migrate
    spec:
      restartPolicy: Never
      serviceAccountName: {{ .Values.name }}
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext:
        {{- include "freightflow.podSecurityContext" . | nindent 8 }}
      containers:
        - name: migrate
          image: {{ include "freightflow.image" . }}
          args: ["migrate"]
          securityContext:
            {{- include "freightflow.containerSecurityContext" . | nindent 12 }}
          env:
            - name: JAVA_OPTS
              value: "-XX:MaxRAMPercentage=50 -XX:+ExitOnOutOfMemoryError -XX:+UseSerialGC -XX:TieredStopAtLevel=1"
            {{- range $key, $value := .Values.migrate.env }}
            - name: {{ $key }}
              value: {{ tpl (toString $value) $ | quote }}
            {{- end }}
          resources:
            requests:
              cpu: 250m
              memory: 256Mi
            limits:
              memory: 256Mi
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: tls
              mountPath: /tls
              readOnly: true
            - name: secrets
              mountPath: /run/secrets
              readOnly: true
            {{- with .Values.extraVolumeMounts }}
            {{- toYaml . | nindent 12 }}
            {{- end }}
      volumes:
        - name: tmp
          emptyDir:
            medium: Memory
            sizeLimit: 16Mi
        {{- include "freightflow.tlsVolume" . | nindent 8 }}
        {{- include "freightflow.secretsVolume" .Values.migrate.secrets | nindent 8 }}
        {{- with .Values.extraVolumes }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
{{- end }}

{{/* KEDA on Kafka consumer lag (section 2): a consumer scales with the events waiting for it, not with its CPU. One
     trigger per topic its group reads; KEDA reads the lag as the service's own Kafka user (Describe on its group and
     topics, ADR 0022), over SCRAM and TLS verified against the internal root. Replicas stay at or under the topics'
     partitions: a seventh consumer of six partitions would idle. */}}
{{- define "freightflow.keda" -}}
apiVersion: v1
kind: Secret
metadata:
  name: {{ .Values.name }}-keda-kafka
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
type: Opaque
stringData:
  # Not secrets: KEDA's TriggerAuthentication reads every parameter from a Secret. The password is Strimzi's.
  username: {{ .Values.keda.kafkaUser }}
  sasl: scram_sha512
  tls: enable
---
apiVersion: keda.sh/v1alpha1
kind: TriggerAuthentication
metadata:
  name: {{ .Values.name }}-kafka
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
spec:
  secretTargetRef:
    - { parameter: sasl, name: {{ .Values.name }}-keda-kafka, key: sasl }
    - { parameter: username, name: {{ .Values.name }}-keda-kafka, key: username }
    - { parameter: password, name: {{ .Values.keda.kafkaUser }}, key: password }
    - { parameter: tls, name: {{ .Values.name }}-keda-kafka, key: tls }
    - { parameter: ca, name: {{ .Values.name }}-tls, key: ca.crt }
---
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
spec:
  scaleTargetRef:
    name: {{ .Values.name }}
  minReplicaCount: {{ .Values.keda.minReplicas }}
  maxReplicaCount: {{ .Values.keda.maxReplicas }}
  pollingInterval: 15
  cooldownPeriod: 300
  advanced:
    horizontalPodAutoscalerConfig:
      behavior:
        scaleDown:
          stabilizationWindowSeconds: 300
  triggers:
    {{- range .Values.keda.topics }}
    - type: kafka
      authenticationRef:
        name: {{ $.Values.name }}-kafka
      metadata:
        bootstrapServers: {{ tpl $.Values.keda.bootstrapServers $ }}
        consumerGroup: {{ $.Values.keda.consumerGroup }}
        topic: {{ . }}
        lagThreshold: {{ $.Values.keda.lagThreshold | quote }}
        activationLagThreshold: "1"
        offsetResetPolicy: earliest
    {{- end }}
{{- end }}
