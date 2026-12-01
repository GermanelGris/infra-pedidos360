# infra — Pedidos360

Infraestructura de despliegue del sistema Pedidos360.

```
Angular (MSAL) ──Bearer JWT──> AWS API Gateway (JWT Authorizer)
                                   │
                                   ▼
                          EC2 · Docker Compose
                          ├─ ms-pedidos360-bff       :8080 (valida JWT + roles)
                          ├─ ms-pedidos360-orders    :8081 (interno) ──publica──┐
                          ├─ ms-pedidos360-catalog   :8082 (interno)            ▼
                          ├─ rabbit1 + rabbit2 (clúster) UI :15672/:15673  cmd.direct    → q.cmd.{email,kitchen,invoice}
                          │                                              orders.events → q.report.orders, q.audit.orders
                          ├─ ms-pedidos360-notify    :8083 (comandos: aviso, cocina, boleta)
                          ├─ ms-pedidos360-report    :8084 (eventos → KPIs, vía BFF solo Admin)
                          ├─ ms-pedidos360-audit     :8085 (eventos → timeline, vía BFF solo Admin)
                          ├─ ms-pedidos360-mq-admin  :8086 (API REST de colas/exchanges/bindings, vía BFF solo Admin)
                          │
                          ├─ zookeeper + kafka1/2/3 (streaming)  Kafka UI :8089
                          │    orders  ──> pedidos360.orders.events ──> report (report-sales-analytics)
                          │    catalog ──> pedidos360.catalog.stock ──> report (report-stock-monitor)
                          │                                         └─> audit  (audit-catalog-trail)
                          └─ ms-pedidos360-kafka-admin :8087 (API REST de tópicos, configs y consumer groups, vía BFF solo Admin)

                          RabbitMQ: ACK/NACK manual, reintentos con cola .retry (TTL) y DLQ.
                          Kafka: reintentos con espera exponencial y DLT (<tópico>.DLT).
                                   │
                                   ▼
                          Amazon RDS MySQL
```

## Estructura

| Carpeta | Uso |
|---|---|
| `apps/compose.yml` | Despliegue en EC2 (bff, orders, catalog, rabbitmq, notify, report, audit, mq-admin) contra Amazon RDS |
| `apps/.env.example` | Variables requeridas (copiar a `.env`, que no se sube) |
| `local/compose.yml` | Entorno local completo: MySQL + RabbitMQ + Kafka + catalog + orders + notify + report + audit + mq-admin + kafka-admin + bff |
| `kafka/compose.yml` | ZooKeeper + 3 brokers + creación de tópicos + Kafka UI (lo incluye `local/compose.yml`, o se levanta solo) |
| `kafka/topics.sh` | Crea o actualiza los tópicos con sus parámetros (idempotente) |
| `kafka/kafka-ops.sh` | Operación por línea de comandos: tópicos, configuración, particiones, consumer groups, lag y offsets |
| `aws/` | Scripts de creación de la infraestructura y primer despliegue |
| `.github/workflows/cd.yml` | Aplica `apps/compose.yml` en la EC2 cuando cambia |

Los repos se clonan uno al lado del otro:

```
pedidos360/
├─ infra/
├─ ms-pedidos360-bff/
├─ ms-pedidos360-orders/
├─ ms-pedidos360-catalog/
├─ ms-pedidos360-notify/
├─ ms-pedidos360-report/
├─ ms-pedidos360-audit/
├─ ms-pedidos360-mq-admin/
└─ ms-pedidos360-kafka-admin/
```

## Local

```bash
cd local
docker compose up -d --build              # todo el backend
docker compose up -d mysql rabbit1 rabbit2 rabbit-policies \
  zookeeper kafka1 kafka2 kafka3 kafka-init kafka-ui   # solo la infraestructura (servicios desde el IDE)
```

- RabbitMQ Management UI: http://localhost:15672 (rabbit1) y http://localhost:15673 (rabbit2), `pedidos360` / `pedidos360`
- Kafka UI: http://localhost:8089 (`KAFKA_UI_PORT` para cambiar el puerto)
- Swagger de los administradores: http://localhost:8086/swagger-ui.html (RabbitMQ) y http://localhost:8087/swagger-ui.html (Kafka)

## Kafka (streaming)

Kafka **complementa** a RabbitMQ, no lo reemplaza. RabbitMQ sigue llevando el trabajo que se hace una sola vez por mensaje (comandos de aviso, cocina y boleta, y los eventos que alimentan los KPIs y el timeline). Kafka guarda un **historial reproducible** de eventos que varios consumidores leen a su propio ritmo, cada uno con sus offsets, para la analítica en tiempo real.

### Clúster (`kafka/compose.yml`)

| Servicio | Imagen | Puertos (host) | Rol |
|---|---|---|---|
| `zookeeper` | `confluentinc/cp-zookeeper:7.5.0` | 2181 | Metadatos del clúster y elección del controller |
| `kafka1`, `kafka2`, `kafka3` | `confluentinc/cp-kafka:7.5.0` | 9092, 9093, 9094 | Brokers. Listener `INTERNAL` (`kafkaN:29092`) para los contenedores y `EXTERNAL` (`localhost:909N`) para el IDE |
| `kafka-init` | `confluentinc/cp-kafka:7.5.0` | — | Ejecuta `topics.sh` cuando los 3 brokers están sanos y termina con código 0 |
| `kafka-ui` | `provectuslabs/kafka-ui:v0.7.2` | 8089 | Administración visual de brokers, tópicos, mensajes y consumer groups |

Parámetros comunes de los brokers: `default.replication.factor=3`, `min.insync.replicas=2`, `__consumer_offsets` con réplica 3, `auto.create.topics.enable=false` (los tópicos se crean siempre con sus parámetros) y retención por defecto de 7 días.

### Tópicos

| Tópico | Particiones | RF | Cleanup | Retención | Key | Productor | Consumer groups |
|---|---|---|---|---|---|---|---|
| `pedidos360.orders.events` | 3 | 3 | `delete` | 7 días / 1 GiB por partición | id del pedido | orders | `report-sales-analytics` |
| `pedidos360.catalog.stock` | 3 | 3 | `compact` | último valor por key | id del producto | catalog | `report-stock-monitor`, `audit-catalog-trail` |
| `pedidos360.orders.events.DLT` | 3 | 3 | `delete` | 30 días | la del original | report | `report-dlt-monitor` |
| `pedidos360.catalog.stock.DLT` | 3 | 3 | `delete` | 30 días | la del original | report, audit | `report-dlt-monitor`, `audit-dlt-monitor` |

- **orders.events** es un historial: se borra por antigüedad y permite *replay* (reiniciar los offsets de un grupo para reprocesar). La key mantiene el orden de los eventos de cada pedido.
- **catalog.stock** es estado: la compactación conserva el último stock de cada producto, así un consumidor nuevo reconstruye el stock vigente leyendo desde el inicio. catalog publica un `SNAPSHOT` de todos los productos al arrancar.
- `min.insync.replicas=2` con `acks=all` en los productores: una escritura se confirma cuando está en al menos 2 brokers, y el sistema sigue escribiendo si cae uno.
- Las DLT tienen las mismas particiones que su tópico porque el `DeadLetterPublishingRecoverer` publica en la misma partición.
- Los tópicos los declaran también los microservicios (`NewTopic` con `TopicBuilder`): el productor su tópico y el consumidor sus DLT, con los mismos parámetros.

### Consumer groups

Cada grupo recibe **todos** los eventos del tópico con sus propios offsets: `report-stock-monitor` y `audit-catalog-trail` leen el mismo tópico para responsabilidades distintas. Dentro de un grupo las particiones se reparten (`concurrency: 3`, un hilo por partición, asignador `CooperativeStickyAssignor`): si se levanta otra instancia del mismo servicio, el grupo se rebalancea y se reparten la carga.

### Errores

| Error | Acción |
|---|---|
| JSON ilegible | `ErrorHandlingDeserializer` lo captura; va a la DLT sin reintentos (con los bytes originales) |
| Payload inválido (Bean Validation sobre el DTO) | A la DLT sin reintentos |
| Error transitorio (base de datos, bloqueo optimista) | `DefaultErrorHandler`: 3 reintentos con espera exponencial (1 s, 2 s, 4 s) y luego a la DLT |

Los headers de la DLT guardan el tópico, la partición y el offset de origen, el consumer group y la excepción. Un listener de cada servicio los registra en el log. El offset del registro fallido se confirma después de enviarlo a la DLT, así un mensaje malo no detiene la partición.

### Operación por línea de comandos

```bash
cd local     # o cd kafka
docker compose run --rm kafka-init sh /scripts/kafka-ops.sh topics
docker compose run --rm kafka-init sh /scripts/kafka-ops.sh describe pedidos360.orders.events
docker compose run --rm kafka-init sh /scripts/kafka-ops.sh alter pedidos360.orders.events retention.ms=172800000
docker compose run --rm kafka-init sh /scripts/kafka-ops.sh groups
docker compose run --rm kafka-init sh /scripts/kafka-ops.sh lag report-sales-analytics
docker compose run --rm kafka-init sh /scripts/kafka-ops.sh reset report-sales-analytics pedidos360.orders.events earliest
```

`reset` requiere que el grupo esté detenido (`docker compose stop report`).

### EC2

La EC2 es una **t3.large** (8 GB): `apps/compose.yml` incluye `kafka/compose.yml`, así que en la misma instancia corren ZooKeeper, los 3 brokers, `kafka-init`, Kafka UI y `kafka-admin`, y orders, catalog, report y audit arrancan con `KAFKA_ENABLED=true`. Kafka UI (8089) se abre en el Security Group solo para "Mi IP", igual que la Management UI de RabbitMQ. Para volver a apagar Kafka basta con `KAFKA_ENABLED=false` en `apps/.env`.

## EC2

```bash
cd apps
cp .env.example .env && nano .env
docker compose up -d --build
curl http://localhost:8080/actuator/health
```

## Clúster RabbitMQ y políticas

El broker es un clúster de dos nodos, `rabbit1` y `rabbit2`, definidos en el mismo compose con un ancla YAML común (`x-rabbit-node`).

| Parámetro | rabbit1 | rabbit2 |
|---|---|---|
| Imagen | `rabbitmq:4-management` | igual |
| Usuario / clave | `RABBITMQ_USER` / `RABBITMQ_PASSWORD` | igual |
| `RABBITMQ_ERLANG_COOKIE` | secreto del `.env` | igual (sin esto no se pueden unir) |
| `hostname` / nombre de nodo | `rabbit1` / `rabbit@rabbit1` | `rabbit2` / `rabbit@rabbit2` |
| Volumen de datos | `rabbit1-data` | `rabbit2-data` |
| Management UI publicada | 15672 | 15673 |

- `rabbitmq/rabbitmq.conf` (montado en ambos) declara el descubrimiento `classic_config` con los dos nodos: el segundo se une solo al primero.
- Los microservicios se conectan con `SPRING_RABBITMQ_ADDRESSES=rabbit1:5672,rabbit2:5672` y, si cae uno, se reconectan al otro.
- Las colas son clásicas y viven en el nodo donde se declararon (`rabbit1`). Para que sobrevivan a la caída de ese nodo habría que declararlas como *quorum queues*.
- Verificación: `docker compose exec rabbit1 rabbitmqctl cluster_status` (Running Nodes: `rabbit@rabbit1`, `rabbit@rabbit2`) o Management UI → Overview → Nodes.

`rabbitmq/policies.sh` lo ejecuta el contenedor `rabbit-policies` cuando el clúster está arriba (luego termina con código 0):

| Policy | Colas | Definición |
|---|---|---|
| `colas-negocio` | `q.cmd.{email,kitchen,invoice}`, `q.report.orders`, `q.audit.orders` | `max-length` 10000, `overflow` reject-publish-dlx, `message-ttl` 24 h |
| `colas-dlq` | `*.dlq` | `max-length` 5000, `message-ttl` 7 días |
| `colas-temporales` | `tmp.*` (creadas desde el administrador) | `expires` 1 h sin uso, `max-length` 1000 |

Se usan policies y no argumentos `x-*` en la declaración porque una policy se cambia en caliente; cambiar los argumentos de una cola existente da `PRECONDITION_FAILED`. Las colas `.retry` no llevan policy: tienen su propio TTL de 5 s.

## API Gateway (HTTP API)

| Configuración | Valor |
|---|---|
| Ruta | `ANY /api/{proxy+}` |
| Integración | HTTP URI `http://<EC2_IP>:8080/api/{proxy}` |
| Authorizer | JWT · issuer `https://login.microsoftonline.com/<TENANT_ID>/v2.0` · audience `<API_CLIENT_ID>` |
| CORS | origin `http://localhost:4200` · headers `authorization, content-type` · métodos `GET, POST, PUT, PATCH, DELETE, OPTIONS` |

## Security Groups

| Recurso | Puerto | Origen |
|---|---|---|
| EC2 | 22 | Mi IP |
| EC2 | 8080 | 0.0.0.0/0 (API Gateway) |
| EC2 | 15672, 15673 | Mi IP (Management UI de rabbit1 y rabbit2) |
| EC2 | 8089 | Mi IP (Kafka UI) |
| RDS | 3306 | Security Group de la EC2 |

## CI/CD (GitHub Actions)

Cada microservicio tiene `.github/workflows/ci-cd.yml`:

1. **CI** (cada push y PR): `./mvnw -B verify` con Java 21.
2. **CD** (push a `main` con pruebas en verde): entra por SSH a la EC2, hace `git pull` en el repo y ejecuta `docker compose up -d --build <servicio>`. Solo se reconstruye el contenedor que cambió.

`infra` tiene `.github/workflows/cd.yml`, que aplica el compose cuando cambia `apps/`. El frontend se publica en GitHub Pages con `deploy-pages.yml`.

Configuración (una vez por repositorio, en *Settings → Secrets and variables → Actions*):

| Secret | Valor |
|---|---|
| `EC2_HOST` | IP elástica de la EC2 |
| `EC2_SSH_KEY` | Contenido completo de `labsuser.pem` |

Los runners de GitHub no tienen IP fija, así que el puerto 22 de la EC2 debe aceptar `0.0.0.0/0`. El acceso sigue protegido porque solo se entra con la llave:

```bash
aws ec2 authorize-security-group-ingress --group-id <SG_EC2> --protocol tcp --port 22 --cidr 0.0.0.0/0
```

> En AWS Academy el laboratorio se apaga: el deploy solo funciona con el lab iniciado y la EC2 encendida. La IP elástica no cambia entre sesiones.

## Autores

Germán Marabolí, Sebastián Velez & Camila Vera

Proyecto Pedidos360 · DSY1107 Desarrollo Cloud Native I · Duoc UC
