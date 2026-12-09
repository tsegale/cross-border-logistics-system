{{- define "freightflow.deployment" -}}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ .Values.name }}
  labels:
    {{- include "freightflow.labels" . | nindent 4 }}
spec:
  {{- /* An HPA, or KEDA's, owns the count when either scales the service. */}}
  {{- if not (or .Values.autoscaling.enabled .Values.keda.enabled) }}
  replicas: {{ .Values.replicas }}
  {{- end }}
  revisionHistoryLimit: 5
  selector:
    matchLabels:
      {{- include "freightflow.selector" . | nindent 6 }}
  # A new pod is ready before an old one goes: a rollout never lowers capacity (section 2, rollout under load).
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxUnavailable: 0
      maxSurge: 1
  template:
    metadata:
      labels:
        {{- include "freightflow.labels" . | nindent 8 }}
        {{- with .Values.podLabels }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
    spec:
      serviceAccountName: {{ .Values.name }}
      automountServiceAccountToken: false
      enableServiceLinks: false
      securityContext:
        {{- include "freightflow.podSecurityContext" . | nindent 8 }}
      # Spring's graceful shutdown drains in-flight requests and stops the Kafka listeners (server.shutdown: graceful);
      # the pre-stop pause first lets the endpoint's removal reach every kube-proxy and the load balancer.
      terminationGracePeriodSeconds: {{ .Values.terminationGracePeriodSeconds }}
      # Each ReplicaSet spreads on its own (pod-template-hash), and a cordoned or tainted node is no domain to spread
      # onto (nodeTaintsPolicy: Honor). Without both, a drain during a rollout deadlocked it on kind: the old pods and
      # the drained node, counted as an empty zone, left no node within the skew for the new pod.
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: {{ .Values.topologySpread.whenUnsatisfiable }}
          nodeTaintsPolicy: Honor
          matchLabelKeys: [pod-template-hash]
          labelSelector:
            matchLabels:
              {{- include "freightflow.selector" . | nindent 14 }}
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          nodeTaintsPolicy: Honor
          matchLabelKeys: [pod-template-hash]
          labelSelector:
            matchLabels:
              {{- include "freightflow.selector" . | nindent 14 }}
      containers:
        - name: {{ .Values.name }}
          image: {{ include "freightflow.image" . }}
          imagePullPolicy: IfNotPresent
          securityContext:
            {{- include "freightflow.containerSecurityContext" . | nindent 12 }}
          ports:
            - name: https
              containerPort: {{ .Values.port }}
              protocol: TCP
            {{- with .Values.managementPort }}
            - name: management
              containerPort: {{ . }}
              protocol: TCP
            {{- end }}
          env:
            - name: JAVA_OPTS
              value: {{ .Values.javaOpts | quote }}
            - name: DEPLOYMENT_ENVIRONMENT
              value: {{ .Values.environment | quote }}
            {{- /* Rendered as templates: an environment's addresses come from its aws.yaml (deploy/environments). */}}
            {{- range $key, $value := .Values.env }}
            - name: {{ $key }}
              value: {{ tpl (toString $value) $ | quote }}
            {{- end }}
          resources:
            # Memory request = limit: the JVM sizes its heap from the limit (ADR 0029), so it must always have it.
            requests:
              cpu: {{ .Values.resources.cpu }}
              memory: {{ .Values.resources.memory }}
            limits:
              memory: {{ .Values.resources.memory }}
          # Probes run curl in the container with the service's own certificate: its one port takes mutual TLS
          # only (ADR 0040), which an httpGet probe cannot present. An exec array, not a shell, so a probe killed
          # at its timeout leaves nothing behind (ADR 0048).
          startupProbe:
            exec:
              command: {{ include "freightflow.probeCommand" (dict "ctx" . "path" "/actuator/health/readiness") }}
            periodSeconds: 3
            timeoutSeconds: 5
            failureThreshold: {{ .Values.probes.startupFailureThreshold }}
          readinessProbe:
            exec:
              command: {{ include "freightflow.probeCommand" (dict "ctx" . "path" "/actuator/health/readiness") }}
            periodSeconds: 10
            timeoutSeconds: 5
            failureThreshold: 3
          livenessProbe:
            exec:
              command: {{ include "freightflow.probeCommand" (dict "ctx" . "path" "/actuator/health/liveness") }}
            periodSeconds: 20
            timeoutSeconds: 5
            failureThreshold: 3
          lifecycle:
            preStop:
              exec:
                command: ["sleep", "{{ .Values.preStopSeconds }}"]
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: tls
              mountPath: /tls
              readOnly: true
            {{- if .Values.secrets }}
            - name: secrets
              mountPath: /run/secrets
              readOnly: true
            {{- end }}
            {{- with .Values.extraVolumeMounts }}
            {{- toYaml . | nindent 12 }}
            {{- end }}
      volumes:
        - name: tmp
          emptyDir:
            medium: Memory
            sizeLimit: {{ .Values.tmpSize }}
        {{- include "freightflow.tlsVolume" . | nindent 8 }}
        {{- if .Values.secrets }}
        {{- include "freightflow.secretsVolume" .Values.secrets | nindent 8 }}
        {{- end }}
        {{- with .Values.extraVolumes }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
{{- end }}

{{/* curl against the service's own port, as its compose healthcheck does. */}}
{{- define "freightflow.probeCommand" -}}
{{- $port := .ctx.Values.probes.port | default .ctx.Values.port -}}
{{- $args := list "curl" "-fsS" "-o" "/dev/null" "--max-time" "4" "--cacert" "/tls/ca.pem" -}}
{{- if .ctx.Values.probes.clientCertificate -}}
{{- $args = concat $args (list "--cert" "/tls/cert.pem" "--key" "/tls/key.pem") -}}
{{- end -}}
{{- $args = append $args (printf "https://localhost:%v%s" $port .path) -}}
{{ toJson $args }}
{{- end }}
