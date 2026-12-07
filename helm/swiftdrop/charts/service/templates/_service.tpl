{{/*
service.render: every Kubernetes object for one service.
Call with (dict "root" $ "name" $name "svc" $svc).
*/}}
{{- define "service.render" -}}
{{- $ctx := . -}}
{{- $root := .root -}}
{{- $g := $root.Values.global -}}
{{- $svc := .svc -}}
{{- /* hasKey, not default: "default" treats 0 as unset, which made replicas: 0 impossible. */ -}}
{{- $replicas := ternary $svc.replicas $g.replicas (hasKey $svc "replicas") | int -}}
{{- $name := .name -}}
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ $name }}
  labels:
    {{- include "service.labels" $ctx | nindent 4 }}
automountServiceAccountToken: false
---
# Non-secret settings for this service; shared settings are in swiftdrop-shared.
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ $name }}-config
  labels:
    {{- include "service.labels" $ctx | nindent 4 }}
data:
  SERVER_PORT: {{ $svc.port | quote }}
  SPRING_APPLICATION_NAME: {{ $name | quote }}
  {{- with $svc.database }}
  {{- $url := include "service.jdbcUrl" $ctx }}
  # Migrations never run at startup: schemas arrive with the Neon restore (scripts/migrate-neon.sh).
  SWIFTDROP_DB_MIGRATE: "false"
  SPRING_DATASOURCE_URL: {{ $url | quote }}
  DB_URL: {{ $url | quote }}
  {{ .envPrefix }}_DB_URL: {{ $url | quote }}
  {{ .envPrefix }}_DB_NAME: {{ .name | quote }}
  PGHOST: {{ $g.database.host | quote }}
  PGPORT: {{ $g.database.port | quote }}
  PGDATABASE: {{ .name | quote }}
  PGSSLMODE: "verify-full"
  PGSSLROOTCERT: {{ printf "%s/%s" $g.database.caMountPath $g.database.caFileName | quote }}
  {{- end }}
  {{- if $svc.rabbitmq }}
  # Amazon MQ: AMQPS with host name verification against the broker's public certificate.
  SPRING_RABBITMQ_HOST: {{ required "global.rabbitmq.host is required" $g.rabbitmq.host | quote }}
  SPRING_RABBITMQ_PORT: {{ $g.rabbitmq.port | quote }}
  SPRING_RABBITMQ_SSL_ENABLED: "true"
  SPRING_RABBITMQ_SSL_VERIFY_HOSTNAME: "true"
  RABBITMQ_HOST: {{ $g.rabbitmq.host | quote }}
  RABBITMQ_PORT: {{ $g.rabbitmq.port | quote }}
  {{- end }}
  {{- range $k, $v := $svc.env }}
  {{ $k }}: {{ tpl (toString $v) $root | quote }}
  {{- end }}
---
# Credentials, synced from AWS Secrets Manager by External Secrets.
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: {{ $name }}-secrets
  labels:
    {{- include "service.labels" $ctx | nindent 4 }}
spec:
  refreshInterval: {{ $g.externalSecrets.refreshInterval }}
  secretStoreRef:
    kind: SecretStore
    name: {{ $g.externalSecrets.storeName }}
  target:
    name: {{ $name }}-secrets
    creationPolicy: Owner
    deletionPolicy: Retain
  data:
    - secretKey: JWT_SECRET
      remoteRef:
        key: {{ include "service.awsSecret" (dict "root" $root "path" "jwt") }}
        property: JWT_SECRET
    {{- with $svc.database }}
    {{- $dbSecret := include "service.awsSecret" (dict "root" $root "path" (printf "db/%s" $name)) }}
    {{- range $env := list "SPRING_DATASOURCE_USERNAME" "DB_USERNAME" "PGUSER" (printf "%s_DB_USERNAME" .envPrefix) (printf "%s_FLYWAY_USER" .envPrefix) }}
    - secretKey: {{ $env }}
      remoteRef:
        key: {{ $dbSecret }}
        property: username
    {{- end }}
    {{- range $env := list "SPRING_DATASOURCE_PASSWORD" "DB_PASSWORD" "PGPASSWORD" (printf "%s_DB_PASSWORD" .envPrefix) (printf "%s_FLYWAY_PASSWORD" .envPrefix) }}
    - secretKey: {{ $env }}
      remoteRef:
        key: {{ $dbSecret }}
        property: password
    {{- end }}
    {{- end }}
    {{- if $svc.rabbitmq }}
    {{- $mqSecret := include "service.awsSecret" (dict "root" $root "path" (printf "mq/%s" $name)) }}
    {{- range $env := list "SPRING_RABBITMQ_USERNAME" "RABBITMQ_USERNAME" }}
    - secretKey: {{ $env }}
      remoteRef:
        key: {{ $mqSecret }}
        property: username
    {{- end }}
    {{- range $env := list "SPRING_RABBITMQ_PASSWORD" "RABBITMQ_PASSWORD" }}
    - secretKey: {{ $env }}
      remoteRef:
        key: {{ $mqSecret }}
        property: password
    {{- end }}
    {{- end }}
    {{- range $svc.secrets }}
    - secretKey: {{ .env }}
      remoteRef:
        key: {{ include "service.awsSecret" (dict "root" $root "path" .secret) }}
        property: {{ .property | default .env }}
    {{- end }}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ $name }}
  labels:
    {{- include "service.labels" $ctx | nindent 4 }}
spec:
  {{- if not $svc.autoscaling.enabled }}
  replicas: {{ $replicas }}
  {{- end }}
  revisionHistoryLimit: 5
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxUnavailable: 0
      maxSurge: 1
  selector:
    matchLabels:
      {{- include "service.selectorLabels" $ctx | nindent 6 }}
  template:
    metadata:
      labels:
        {{- include "service.labels" $ctx | nindent 8 }}
      annotations:
        # Roll pods when non-secret settings change.
        checksum/config: {{ toJson (list $svc $g) | sha256sum }}
        {{- if $g.observability.applicationSignals }}
        # CloudWatch Application Signals: OpenTelemetry Java agent, traces to X-Ray.
        instrumentation.opentelemetry.io/inject-java: "true"
        {{- end }}
    spec:
      serviceAccountName: {{ $name }}
      automountServiceAccountToken: false
      enableServiceLinks: false
      terminationGracePeriodSeconds: 45
      securityContext:
        runAsNonRoot: true
        runAsUser: 1000
        runAsGroup: 1000
        fsGroup: 1000
        seccompProfile:
          type: RuntimeDefault
      nodeSelector:
        swiftdrop.io/workload: {{ $g.nodeWorkload | default "apps" }}
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              {{- include "service.selectorLabels" $ctx | nindent 14 }}
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              {{- include "service.selectorLabels" $ctx | nindent 14 }}
      containers:
        - name: {{ $name }}
          image: {{ include "service.image" $ctx }}
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: {{ $svc.port }}
          env:
            # Set here, not through envFrom, so the Application Signals agent appends to it.
            - name: JAVA_TOOL_OPTIONS
              value: {{ $svc.javaToolOptions | default $g.javaToolOptions | quote }}
          envFrom:
            - configMapRef:
                name: swiftdrop-shared
            - configMapRef:
                name: {{ $name }}-config
            - secretRef:
                name: {{ $name }}-secrets
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          resources:
            {{- toYaml ($svc.resources | default $g.resources) | nindent 12 }}
          # Database or broker outages make a pod unready, never restart it.
          startupProbe:
            httpGet:
              path: /actuator/health/liveness
              port: http
            periodSeconds: 5
            timeoutSeconds: 3
            failureThreshold: 60
          readinessProbe:
            httpGet:
              path: /actuator/health/readiness
              port: http
            periodSeconds: 10
            timeoutSeconds: 3
            failureThreshold: 3
          livenessProbe:
            httpGet:
              path: /actuator/health/liveness
              port: http
            periodSeconds: 20
            timeoutSeconds: 3
            failureThreshold: 3
          lifecycle:
            preStop:
              # Let the ALB deregister the target before Spring Boot stops accepting requests.
              sleep:
                seconds: 10
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            {{- if $svc.database }}
            - name: rds-ca
              mountPath: {{ $g.database.caMountPath }}
              readOnly: true
            {{- end }}
      volumes:
        - name: tmp
          emptyDir:
            sizeLimit: 128Mi
        {{- if $svc.database }}
        - name: rds-ca
          configMap:
            name: rds-ca-bundle
        {{- end }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ $name }}
  labels:
    {{- include "service.labels" $ctx | nindent 4 }}
spec:
  type: ClusterIP
  selector:
    {{- include "service.selectorLabels" $ctx | nindent 4 }}
  ports:
    - name: http
      port: {{ $svc.port }}
      targetPort: http
{{- /* A PodDisruptionBudget only when at least two replicas run: with one replica, minAvailable: 1
       would block every node drain (upgrades, autoscaler scale-down, Spot rebalancing). */}}
{{- $minPods := ternary ($svc.autoscaling.minReplicas | default 2) $replicas $svc.autoscaling.enabled | int }}
{{- if ge $minPods 2 }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ $name }}
  labels:
    {{- include "service.labels" $ctx | nindent 4 }}
spec:
  minAvailable: 1
  selector:
    matchLabels:
      {{- include "service.selectorLabels" $ctx | nindent 6 }}
{{- end }}
{{- if $svc.autoscaling.enabled }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ $name }}
  labels:
    {{- include "service.labels" $ctx | nindent 4 }}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: {{ $name }}
  minReplicas: {{ $svc.autoscaling.minReplicas | default 2 }}
  maxReplicas: {{ $svc.autoscaling.maxReplicas | default 6 }}
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: {{ $svc.autoscaling.targetCPUUtilization | default 70 }}
{{- end }}
---
# Default deny is in networkpolicy-default.yaml. Pods of the application may call this service;
# api-gateway additionally accepts the ALB (public subnets, IP targets). Kubelet probes from the
# node are always allowed.
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: {{ $name }}
  labels:
    {{- include "service.labels" $ctx | nindent 4 }}
spec:
  podSelector:
    matchLabels:
      {{- include "service.selectorLabels" $ctx | nindent 6 }}
  policyTypes: ["Ingress"]
  ingress:
    - from:
        - podSelector:
            matchLabels:
              app.kubernetes.io/part-of: swiftdrop
      ports:
        - port: {{ $svc.port }}
          protocol: TCP
    {{- if and $svc.ingress (ne $g.ingress.albEnabled false) }}
    - from:
        {{- range ($g.ingress.sourceCidrs | default $g.publicSubnetCidrs) }}
        - ipBlock:
            cidr: {{ . }}
        {{- end }}
      ports:
        - port: {{ $svc.port }}
          protocol: TCP
    {{- end }}
    {{- if and $svc.ingress $g.publicIngress $g.publicIngress.enabled }}
    # Traefik (HTTPS path, global.publicIngress).
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: {{ $g.publicIngress.controllerNamespace }}
          podSelector:
            matchLabels:
              app.kubernetes.io/name: traefik
      ports:
        - port: {{ $svc.port }}
          protocol: TCP
    {{- end }}
{{- end }}
