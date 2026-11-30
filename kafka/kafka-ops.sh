#!/bin/sh
# Operación del clúster Kafka desde la línea de comandos (alternativa a ms-pedidos360-kafka-admin y Kafka UI).
#
# Uso (desde infra/local o infra/kafka):
#   docker compose run --rm kafka-init sh /scripts/kafka-ops.sh <comando> [args]
#
#   topics                              lista los tópicos
#   describe <topic>                    particiones, líder, réplicas, ISR y configuración
#   create <topic> <part> [k=v,...]     crea un tópico (réplicas = $REPLICAS)
#   alter <topic> <k=v,...>             modifica configuración (p. ej. retention.ms=86400000)
#   partitions <topic> <n>              aumenta particiones (Kafka no permite reducirlas)
#   delete <topic>                      elimina un tópico
#   groups                              lista los consumer groups
#   lag <group>                         offsets y lag por partición de un grupo
#   reset <group> <topic> <earliest|latest|offset:N>   reinicia offsets (el grupo debe estar detenido)
set -e

BOOTSTRAP="${BOOTSTRAP:-kafka1:29092}"
REPLICAS="${REPLICAS:-3}"
cmd="$1"; shift || true

case "$cmd" in
  topics)
    kafka-topics --bootstrap-server "$BOOTSTRAP" --list --exclude-internal ;;
  describe)
    kafka-topics --bootstrap-server "$BOOTSTRAP" --describe --topic "$1"
    kafka-configs --bootstrap-server "$BOOTSTRAP" --describe --entity-type topics --entity-name "$1" ;;
  create)
    args=""
    [ -n "$3" ] && for kv in $(echo "$3" | tr ',' ' '); do args="$args --config $kv"; done
    # shellcheck disable=SC2086
    kafka-topics --bootstrap-server "$BOOTSTRAP" --create --topic "$1" --partitions "$2" \
      --replication-factor "$REPLICAS" $args ;;
  alter)
    kafka-configs --bootstrap-server "$BOOTSTRAP" --alter --entity-type topics --entity-name "$1" --add-config "$2" ;;
  partitions)
    kafka-topics --bootstrap-server "$BOOTSTRAP" --alter --topic "$1" --partitions "$2" ;;
  delete)
    kafka-topics --bootstrap-server "$BOOTSTRAP" --delete --topic "$1" ;;
  groups)
    kafka-consumer-groups --bootstrap-server "$BOOTSTRAP" --list --state ;;
  lag)
    kafka-consumer-groups --bootstrap-server "$BOOTSTRAP" --describe --group "$1" --members --verbose
    kafka-consumer-groups --bootstrap-server "$BOOTSTRAP" --describe --group "$1" ;;
  reset)
    case "$3" in
      earliest) target="--to-earliest" ;;
      latest)   target="--to-latest" ;;
      offset:*) target="--to-offset ${3#offset:}" ;;
      *) echo "destino inválido: $3 (earliest | latest | offset:N)"; exit 2 ;;
    esac
    # shellcheck disable=SC2086
    kafka-consumer-groups --bootstrap-server "$BOOTSTRAP" --group "$1" --topic "$2" --reset-offsets $target --execute ;;
  *)
    sed -n '2,17p' "$0"; exit 2 ;;
esac
