#!/bin/sh
# Crea (o actualiza) los tópicos de Pedidos360 con los parámetros de cada flujo de datos. Idempotente:
# --if-not-exists al crear y --alter al final, así un cambio de retención se aplica volviendo a ejecutarlo.
#
#   Tópico                          Particiones  RF  cleanup  Retención        Flujo
#   pedidos360.orders.events             3        3  delete   7 días / 1 GiB   historial de eventos de pedidos (replay)
#   pedidos360.catalog.stock             3        3  compact  último por key   stock vigente de cada producto
#   pedidos360.orders.events.DLT         3        3  delete   30 días          eventos que no se pudieron procesar
#   pedidos360.catalog.stock.DLT         3        3  delete   30 días          idem
#
# Las DLT tienen las mismas particiones que su tópico: el DeadLetterPublishingRecoverer publica en la misma partición.
set -e

BOOTSTRAP="${BOOTSTRAP:-kafka1:29092}"
REPLICAS="${REPLICAS:-3}"
MIN_ISR="${MIN_ISR:-2}"
# Con un solo broker min.insync.replicas no puede ser mayor que la réplica
[ "$REPLICAS" -lt "$MIN_ISR" ] && MIN_ISR="$REPLICAS"

ORDERS_EVENTS_CONFIG="cleanup.policy=delete,retention.ms=604800000,retention.bytes=1073741824,min.insync.replicas=${MIN_ISR},max.message.bytes=1048576"
CATALOG_STOCK_CONFIG="cleanup.policy=compact,min.cleanable.dirty.ratio=0.1,segment.ms=3600000,min.compaction.lag.ms=60000,delete.retention.ms=86400000,min.insync.replicas=${MIN_ISR}"
DLT_CONFIG="cleanup.policy=delete,retention.ms=2592000000,min.insync.replicas=${MIN_ISR}"

topic() {
  name="$1"; partitions="$2"; configs="$3"
  echo ">> ${name} (particiones=${partitions}, réplicas=${REPLICAS})"
  config_args=""
  for kv in $(echo "$configs" | tr ',' ' '); do
    config_args="$config_args --config $kv"
  done
  # shellcheck disable=SC2086
  kafka-topics --bootstrap-server "$BOOTSTRAP" --create --if-not-exists --topic "$name" \
    --partitions "$partitions" --replication-factor "$REPLICAS" $config_args
  # Si el tópico ya existía: aplica los parámetros vigentes (retención, cleanup policy, min ISR...)
  kafka-configs --bootstrap-server "$BOOTSTRAP" --alter --entity-type topics --entity-name "$name" \
    --add-config "$configs"
}

echo "Esperando el clúster en ${BOOTSTRAP}..."
kafka-broker-api-versions --bootstrap-server "$BOOTSTRAP" > /dev/null

topic pedidos360.orders.events      3 "$ORDERS_EVENTS_CONFIG"
topic pedidos360.catalog.stock      3 "$CATALOG_STOCK_CONFIG"
topic pedidos360.orders.events.DLT  3 "$DLT_CONFIG"
topic pedidos360.catalog.stock.DLT  3 "$DLT_CONFIG"

echo
echo "== Tópicos del sistema"
kafka-topics --bootstrap-server "$BOOTSTRAP" --describe --topic 'pedidos360\..*'
echo "Listo."
