#!/usr/bin/env bash
# zfs-disk-replace-v2.sh — Assistant interactif pour remplacement disque ZFS (TrueNAS SCALE / Linux)
# Spécificités:
#  - Demande d'abord quel disque mettre OFFLINE, puis propose l'extinction propre.
#  - Après redémarrage, inventorie les disques (by-id ↔ sdX) et indique s'ils sont attachés à un pool (ATTACHED) ou non (FREE).
#  - Permet de sélectionner un disque OFFLINE et un NOUVEAU disque en affichant MODELE / NUM_SERIE / TAILLE pour éviter toute erreur.
#  - Lance zpool replace puis affiche le resilver avec rafraîchissement toutes les 2s.
#  - Peut aussi être utilisé en étapes distinctes via options : offline | replace | inventory | expand
#
# Auteur: ChatGPT pour Mathieu (Groupe Baudelet)

set -euo pipefail

has_cmd(){ command -v "$1" >/dev/null 2>&1; }
die(){ echo "[ERREUR] $*" >&2; exit 1; }
ask(){ read -rp "$1" ans; echo "$ans"; }
confirm(){ local q="$1"; read -rp "$q (oui/non): " r; [[ "$r" =~ ^(oui|o|yes|y)$ ]]; }

require_tools(){ local tools=(zpool lsblk awk grep sed readlink column tput); for t in "${tools[@]}"; do has_cmd "$t" || die "Commande manquante: $t"; done; }

header(){ echo; tput bold 2>/dev/null || true; echo "==== $* ===="; tput sgr0 2>/dev/null || true; }

# ---------- Inventaire & helpers ----------
byid_rows(){ ls -l /dev/disk/by-id/ 2>/dev/null | grep -E " ata-| nvme-" | awk '{print $9, $11}' | sed 's/-> //; s#^##' | awk '{print $1, $2}'; }
byid_to_dev(){ readlink -f "$1" | xargs basename; }
lsblk_triplet(){ lsblk -d -no MODEL,SERIAL,SIZE "/dev/$1" 2>/dev/null || echo "UNKNOWN UNKNOWN UNKNOWN"; }
format_info(){
  local path="$1" real dev model serial size
  if [[ "$path" == /dev/disk/by-id/* ]]; then real="$path"; elif [[ "$path" == /dev/* ]]; then real="$path"; else real="/dev/$path"; fi
  dev=$(byid_to_dev "$real")
  read -r model serial size < <(lsblk_triplet "$dev")
  printf "%s  [dev=%s]  %s  SN=%s  size=%s" "$real" "$dev" "$model" "$serial" "$size"
}

print_inventory(){
  header "Inventaire disques (lsblk)"; lsblk -o NAME,SIZE,MODEL,SERIAL,TRAN,TYPE | sed 's/^/  /'
  header "Identifiants stables (by-id -> périphérique)"; printf "  %-60s %s\n" "BY-ID" "CIBLE"; byid_rows | while read -r id tgt; do printf "  %-60s %s\n" "$id" "$tgt"; done
}

pools(){ zpool list -H -o name; }
pick_pool(){ mapfile -t P < <(pools); (( ${#P[@]} )) || die "Aucun pool ZFS."; if (( ${#P[@]}==1 )); then echo "${P[0]}"; return; fi; echo "Pools:"; local i=1; for p in "${P[@]}"; do echo "  [$i] $p"; ((i++)); done; local idx; idx=$(ask "Sélection du pool [1-${#P[@]}]: "); [[ $idx =~ ^[0-9]+$ ]] || die "Choix invalide"; (( idx>=1 && idx<=${#P[@]} )) || die "Hors plage"; echo "${P[$((idx-1))]}"; }

pool_members_byid(){ local pool="$1"; zpool status -P "$pool" | awk '/by-id\//{print $1}' | sed 's/^\t*//; s#(/.*##' | grep -E '/dev/disk/by-id/' || true; }
offline_candidates(){ local pool="$1"; zpool status "$pool" | awk '/OFFLINE|FAULTED/ {print $1}' | sed 's/^\t*//' || true; }

mark_attached(){
  mapfile -t MEM < <(zpool status -P | grep '/dev/disk/by-id/' | awk '{print $1}' | sed 's#(/.*##')
  byid_rows | while read -r id tgt; do
    local path="/dev/disk/by-id/$id" state="FREE"
    for m in "${MEM[@]:-}"; do [[ "$m" == "$path" ]] && { state="ATTACHED"; break; }; done
    local dev model serial size; dev=$(byid_to_dev "$path"); read -r model serial size < <(lsblk_triplet "$dev")
    printf "%s;%s;%s;dev=%s;SN=%s;size=%s\n" "$state" "$id" "$tgt" "$dev" "$serial" "$size"
  done | column -t -s ';'
}

menu_select(){ local -a items=("$@"); local i=1; for it in "${items[@]}"; do printf "  [%d] %s\n" "$i" "$it"; ((i++)); done; local idx; idx=$(ask "Sélection [1-${#items[@]}]: "); [[ $idx =~ ^[0-9]+$ ]] || die "Choix invalide"; (( idx>=1 && idx<=${#items[@]} )) || die "Hors plage"; echo "$((idx-1))"; }

# ---------- Étape A : mettre un disque OFFLINE puis éteindre ----------
offline_flow(){
  local pool; pool=$(pick_pool)
  header "Membres du pool $pool"; zpool status -P "$pool" | sed 's/^/  /'
  header "Sélection du disque à mettre OFFLINE (avec modèle / n° série / taille)"
  mapfile -t MEMS < <(pool_members_byid "$pool"); (( ${#MEMS[@]} )) || die "Impossible de lister les membres by-id."
  local DISP=(); for m in "${MEMS[@]}"; do DISP+=("$(format_info "$m")"); done
  local idx; idx=$(menu_select "${DISP[@]}")
  local target="${MEMS[$idx]}"
  echo "[ACTION] zpool offline $pool $target"; zpool offline "$pool" "$target"
  zpool status "$pool" | sed 's/^/  /'
  if confirm "Éteindre proprement la machine maintenant pour remplacement physique ?"; then echo "[ACTION] shutdown -h now"; shutdown -h now; else echo "OK — éteins quand tu veux, remplace le disque, puis redémarre et relance ce script (replace)."; fi
}

# ---------- Étape B : après redémarrage, remplacer le OFFLINE par un nouveau ----------
replace_flow(){
  local pool; pool=$(pick_pool)
  header "État actuel du pool ($pool)"; zpool status -P "$pool" | sed 's/^/  /'
  header "Disques présents et attachement aux pools"; mark_attached | sed 's/^/  /'

  header "Sélectionne un disque OFFLINE/FAULTED à remplacer"
  mapfile -t OFFS < <(offline_candidates "$pool"); (( ${#OFFS[@]} )) || die "Aucun disque OFFLINE/FAULTED détecté dans $pool. (Lance d'abord l'étape OFFLINE)"
  local DISP_OFF=(); for o in "${OFFS[@]}"; do DISP_OFF+=("$(format_info "$o")"); done
  local off_idx; off_idx=$(menu_select "${DISP_OFF[@]}")
  local old_member="${OFFS[$off_idx]}"

  header "Sélectionne le NOUVEAU disque (by-id) — préférence aux FREE"
  mapfile -t FREEIDS < <(mark_attached | awk '/^FREE/ {print $2}')
  if (( ${#FREEIDS[@]} == 0 )); then echo "Aucun disque FREE détecté, affichage de tous les by-id."; mapfile -t FREEIDS < <(byid_rows | awk '{print $1}'); fi
  local DISP_NEW=(); for id in "${FREEIDS[@]}"; do DISP_NEW+=("$(format_info "/dev/disk/by-id/$id")"); done
  local new_idx; new_idx=$(menu_select "${DISP_NEW[@]}")
  local new_id="${FREEIDS[$new_idx]}"

  echo; echo "Ancien (OFFLINE) : $(format_info "$old_member")"; echo "Nouveau          : $(format_info "/dev/disk/by-id/$new_id")"
  confirm "Confirmer le remplacement ?" || die "Annulé."

  # Nettoyage optionnel des anciennes signatures sur le nouveau disque
  local tgtdev; tgtdev=$(byid_to_dev "/dev/disk/by-id/$new_id")
  if confirm "Nettoyer d'éventuelles anciennes métadonnées (wipefs -a /dev/$tgtdev) ?"; then wipefs -a "/dev/$tgtdev" || true; fi

  echo "[ACTION] zpool replace $pool $old_member /dev/disk/by-id/$new_id"
  zpool replace "$pool" "$old_member" "/dev/disk/by-id/$new_id"

  header "Suivi du resilver (rafraîchissement 2s) — Ctrl+C pour sortir"
  while true; do date; zpool status "$pool" | sed 's/^/  /'; sleep 2; done
}

# ---------- Étendre la capacité après remplacement de tous les disques ----------
expand_flow(){ local pool; pool=$(pick_pool); echo "[ACTION] zpool online -e $pool"; zpool online -e "$pool" || true; echo "[INFO] Si aucune extension n'est visible: zpool export $pool && zpool import $pool"; zpool list; }

# ---------- Assistant principal (wizard) ----------
wizard_flow(){
  header "Assistant remplacement disque ZFS"
  if confirm "As-tu DÉJÀ redémarré après avoir remplacé physiquement un disque ?"; then
    replace_flow
  else
    offline_flow
  fi
}

main(){
  require_tools
  case "${1:-}" in
    offline) offline_flow ;;
    replace) replace_flow ;;
    inventory) print_inventory ;;
    expand) expand_flow ;;
    *) wizard_flow ;;
  esac
}

main "$@"
