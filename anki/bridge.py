#!/usr/bin/env python3
"""Puente con Anki: crea y actualiza notas en una colección de Anki y la sincroniza con AnkiWeb.

Lo lanza el CLI de Node (`anki-sync`); no se usa a mano. Lee un JSON por la entrada estándar y escribe UNA línea JSON
por la salida: {"ok": true, "data": {...}} o {"ok": false, "error": {"kind": ..., "message": ...}}.

Usa la biblioteca `anki` de Python (la misma que lleva Anki por dentro), como hace apy: no hace falta tener Anki
abierto. Pero si Anki está abierto sobre la misma colección, esta queda bloqueada y el puente lo dice (kind "locked").

Reglas de seguridad:
  * Nunca borra notas ni tarjetas.
  * Antes de escribir hace una copia de seguridad de la colección (la normal de Anki, con su intervalo mínimo).
  * Si AnkiWeb pide una sincronización COMPLETA (sustituir un lado por el otro), NO la hace sola: lo cuenta y deja
    los cambios guardados en la colección local. Solo la hace si se le pide expresamente (fullSync).
  * La clave de sincronización de AnkiWeb se lee del perfil de Anki y no se imprime nunca.

Entrada (todos los campos son opcionales salvo `notes`):
  baseDir        carpeta de datos de Anki (por defecto ~/.local/share/Anki2)
  profile        perfil de Anki (por defecto el último que se usó)
  collectionPath ruta directa a un collection.anki2 (para pruebas; ignora baseDir y profile)
  deck           mazo donde se crean las notas que no piden otro (por defecto "Obsidian")
  createDecks    mazos que hay que tener creados aunque aún no tengan tarjetas (los nuevos que se eligieron en la interfaz)
  op             "decks": solo lista los mazos de la colección (no escribe ni sincroniza)
  notes          lista de notas (ver core/src/anki.ts) con, para las de imagen, `imagePath`. Cada una puede traer
                 `deck`: el mazo que pide su nota; sus tarjetas se crean ahí y, si ya existían en otro mazo, se mueven
  sync           sincronizar con AnkiWeb después de escribir (por defecto true)
  syncAlways     sincronizar aunque no se haya cambiado nada
  fullSync       "upload" | "download": permite la sincronización completa en esa dirección
  dryRun         no escribe nada: solo cuenta qué se añadiría y qué ya existe
  auth           {username, password, endpoint}: iniciar sesión así en vez de usar la clave del perfil
                 (para servidores de sincronización propios y para las pruebas)
"""

from __future__ import annotations

import hashlib
import html
import json
import os
import pickle
import sqlite3
import sys
import time
import traceback
from pathlib import Path
from typing import Any

os.environ.setdefault("RUST_LOG", "warn")

TAG_PREFIX = "obs-"
DEFAULT_DECK = "Obsidian"


class BridgeError(Exception):
    def __init__(self, kind: str, message: str) -> None:
        super().__init__(message)
        self.kind = kind
        self.message = message


# ---------------------------------------------------------------- perfil de Anki


def default_base_dir() -> Path:
    if sys.platform == "darwin":
        return Path.home() / "Library" / "Application Support" / "Anki2"
    if sys.platform.startswith("win"):
        return Path(os.environ.get("APPDATA", str(Path.home()))) / "Anki2"
    data = os.environ.get("XDG_DATA_HOME") or str(Path.home() / ".local" / "share")
    return Path(data) / "Anki2"


def read_profile(base: Path, wanted: str | None) -> tuple[str, dict[str, Any]]:
    """Nombre y datos del perfil. Los perfiles de Anki son pickles dentro de prefs21.db (su propio formato)."""
    db = base / "prefs21.db"
    if not db.is_file():
        raise BridgeError("no_profile", f"No encuentro los datos de Anki en {base}. Abre Anki una vez para crear tu perfil.")
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    try:
        rows = {name: data for name, data in con.execute("select name, data from profiles")}
    finally:
        con.close()
    meta = pickle.loads(rows["_global"]) if "_global" in rows else {}
    perfiles = [n for n in rows if n != "_global"]
    if not perfiles:
        raise BridgeError("no_profile", "Anki no tiene ningún perfil.")
    nombre = wanted or meta.get("last_loaded_profile_name") or perfiles[0]
    if nombre not in rows or nombre == "_global":
        raise BridgeError("no_profile", f"No existe el perfil de Anki «{nombre}». Perfiles: {', '.join(perfiles)}.")
    return nombre, pickle.loads(rows[nombre])


# ---------------------------------------------------------------- colección


def open_collection(path: str):
    from anki.collection import Collection

    cwd = os.getcwd()  # Anki cambia el directorio de trabajo
    try:
        return Collection(path)
    except Exception as e:  # DBError y similares
        texto = str(e).lower()
        if "locked" in texto or "busy" in texto or "already open" in texto:
            raise BridgeError("locked", "La colección de Anki está en uso (¿Anki está abierto?). Ciérralo y vuelve a intentarlo.") from e
        raise BridgeError("open_failed", f"No se pudo abrir la colección de Anki: {e}") from e
    finally:
        os.chdir(cwd)


def find_notetype(col, nombres: list[str], kind: int):
    for n in nombres:
        nt = col.models.by_name(n)
        if nt:
            return nt
    for m in col.models.all():
        if m.get("originalStockKind") == kind:
            return m
    raise BridgeError("no_notetype", f"La colección no tiene el tipo de nota «{nombres[0]}».")


def tag_for(identity: str) -> str:
    return TAG_PREFIX + hashlib.sha1(identity.encode("utf-8")).hexdigest()[:16]


def find_existing(col, tag: str):
    for nid in col.find_notes(f"tag:{tag}"):
        note = col.get_note(nid)
        if tag in note.tags:
            return note
    return None


class Writer:
    """Aplica las notas a la colección. Cuenta lo que hace y no borra nada."""

    def __init__(self, col, deck: str, dry_run: bool) -> None:
        self.col = col
        self.dry_run = dry_run
        self.deck_name = deck
        self.created_decks: list[str] = []
        self._decks: dict[str, int] = {}
        self.deck_id = self.did(deck)
        self.added = 0
        self.updated = 0
        self.unchanged = 0
        self.moved = 0
        self.failed: list[dict[str, str]] = []
        self._backup_done = False
        self.basic = find_notetype(col, ["Basic"], 1)
        self.cloze = find_notetype(col, ["Cloze"], 5)
        self.io = find_notetype(col, ["Image Occlusion"], 6)

    def did(self, nombre: str):
        """Id del mazo con ese nombre; lo crea si no existe (y lo cuenta). En simulación no crea nada."""
        if self.dry_run:
            return None
        if nombre not in self._decks:
            if self.col.decks.id_for_name(nombre) is None:
                self.created_decks.append(nombre)
            self._decks[nombre] = self.col.decks.id(nombre)
        return self._decks[nombre]

    def mover(self, existente, n: dict[str, Any]) -> bool:
        """Si la nota pide un mazo y sus tarjetas están en otro, las mueve. Sin mazo pedido no toca nada."""
        if not n.get("deck"):
            return False
        destino = self.did(str(n["deck"]))
        fuera = [c for c in existente.card_ids() if self.col.get_card(c).did != destino]
        if not fuera:
            return False
        self.backup()
        self.col.set_deck(fuera, destino)
        self.moved += 1
        return True

    def backup(self) -> None:
        """Copia de seguridad previa a la primera escritura (la normal de Anki: respeta su intervalo mínimo)."""
        if self._backup_done or self.dry_run:
            return
        self._backup_done = True
        carpeta = Path(self.col.path).parent / "backups"
        carpeta.mkdir(exist_ok=True)
        try:
            self.col.create_backup(backup_folder=str(carpeta), force=False, wait_for_completion=True)
        except Exception as e:  # una copia que falla no debe impedir el trabajo, pero se cuenta
            print(f"aviso: no se pudo hacer la copia de seguridad: {e}", file=sys.stderr)

    def media(self, ruta: str | None) -> str:
        if not ruta or not os.path.isfile(ruta):
            raise BridgeError("image_missing", "no se encontró la imagen de la tarjeta")
        return self.col.media.add_file(ruta)

    # --- una nota
    def apply(self, n: dict[str, Any]) -> None:
        identity = n["identity"]
        tag = tag_for(identity)
        etiquetas = [*n.get("tags", []), tag]
        existente = find_existing(self.col, tag)
        if self.dry_run:
            self.unchanged += 1 if existente else 0
            self.added += 0 if existente else 1
            return
        kind = n["type"]
        if kind == "occlusion":
            self.occlusion(n, etiquetas, existente)
            return
        campos = self.campos(n)
        if existente is None:
            self.backup()
            nt = {"basic": self.basic, "image": self.basic, "cloze": self.cloze}[kind]
            nota = self.col.new_note(nt)
            for i, valor in enumerate(campos):
                nota.fields[i] = valor
            for t in etiquetas:
                nota.add_tag(t)
            self.col.add_note(nota, self.did(str(n["deck"])) if n.get("deck") else self.deck_id)
            self.added += 1
            return
        movida = self.mover(existente, n)
        cambios = [i for i, valor in enumerate(campos) if existente.fields[i] != valor]
        faltan = [t for t in etiquetas if t not in existente.tags]
        if not cambios and not faltan:
            if not movida:
                self.unchanged += 1
            return
        self.backup()
        for i in cambios:
            existente.fields[i] = campos[i]
        for t in faltan:
            existente.add_tag(t)
        self.col.update_note(existente)
        self.updated += 1

    def campos(self, n: dict[str, Any]) -> list[str]:
        if n["type"] == "basic":
            return [n["front"], n["back"]]
        if n["type"] == "cloze":
            return [n["text"]]
        nombre = self.media(n.get("imagePath"))
        return [f'<img src="{html.escape(nombre)}"><br>{n["front"]}', n["back"]]

    def occlusion(self, n: dict[str, Any], etiquetas: list[str], existente) -> None:
        ruta = n.get("imagePath")
        if not ruta or not os.path.isfile(ruta):
            raise BridgeError("image_missing", "no se encontró la imagen de la tarjeta")
        if existente is None:
            self.backup()
            self.col.add_image_occlusion_note(
                image_path=ruta,
                occlusions=n["occlusions"],
                header=n["header"],
                back_extra=n["backExtra"],
                tags=etiquetas,
                notetype_id=self.io["id"],
            )
            nueva = find_existing(self.col, tag_for(n["identity"]))
            if nueva is None:
                raise BridgeError("add_failed", "Anki no creó la nota de oclusión")
            self.col.set_deck([c.id for c in nueva.cards()], self.did(str(n["deck"])) if n.get("deck") else self.deck_id)
            self.added += 1
            return
        movida = self.mover(existente, n)
        igual = existente["Occlusion"] == n["occlusions"] and existente["Header"] == n["header"] and existente["Back Extra"] == n["backExtra"]
        faltan = [t for t in etiquetas if t not in existente.tags]
        if igual and not faltan:
            if not movida:
                self.unchanged += 1
            return
        self.backup()
        self.col.update_image_occlusion_note(
            note_id=existente.id,
            occlusions=n["occlusions"],
            header=n["header"],
            back_extra=n["backExtra"],
            tags=sorted({*existente.tags, *etiquetas}),
        )
        self.updated += 1


# ---------------------------------------------------------------- sincronización


def make_auth(col, perfil: dict[str, Any] | None, auth_in: dict[str, Any] | None):
    from anki.sync import SyncAuth

    if auth_in:
        try:
            return col.sync_login(username=auth_in["username"], password=auth_in["password"], endpoint=auth_in.get("endpoint"))
        except Exception as e:
            raise BridgeError("auth", f"No se pudo iniciar sesión en el servidor de sincronización: {e}") from e
    hkey = (perfil or {}).get("syncKey")
    if not hkey:
        raise BridgeError("auth", "Este perfil de Anki no tiene la sesión de AnkiWeb iniciada. Abre Anki, entra en tu cuenta (Sincronizar) y vuelve a intentarlo.")
    return SyncAuth(
        hkey=hkey,
        endpoint=(perfil or {}).get("currentSyncUrl") or (perfil or {}).get("customSyncUrl") or None,
        io_timeout_secs=(perfil or {}).get("networkTimeout") or 30,
    )


def do_sync(col, perfil, auth_in, full_sync: str | None, backup) -> dict[str, Any]:
    auth = make_auth(col, perfil, auth_in)
    try:
        out = col.sync_collection(auth, True)
    except BridgeError:
        raise
    except Exception as e:
        texto = str(e)
        bajo = texto.lower()
        if "auth" in bajo or "403" in bajo or "401" in bajo:
            raise BridgeError("auth", "AnkiWeb rechazó la sesión: vuelve a iniciar sesión en Anki (Sincronizar).") from e
        raise BridgeError("network", f"No se pudo sincronizar con AnkiWeb: {texto}") from e
    if out.new_endpoint:
        auth.endpoint = out.new_endpoint
    resultado: dict[str, Any] = {"synced": True, "needsFullSync": None, "serverMessage": out.server_message or None}
    if out.required in (out.FULL_UPLOAD, out.FULL_DOWNLOAD, out.FULL_SYNC):
        direccion = {out.FULL_UPLOAD: "upload", out.FULL_DOWNLOAD: "download"}.get(out.required, "choose")
        if full_sync is None or (direccion != "choose" and full_sync != direccion):
            # Sustituir un lado por el otro puede perder datos: no se hace sin que se pida a propósito
            return {**resultado, "synced": False, "needsFullSync": direccion}
        backup()
        subir = full_sync == "upload"
        col.close_for_full_sync()
        try:
            col.full_upload_or_download(auth=auth, server_usn=None, upload=subir)
        finally:
            col.reopen(after_full_sync=True)
        resultado["fullSync"] = full_sync
    cwd = os.getcwd()
    try:
        os.chdir(col.media.dir())
        col.sync_media(auth)
        while True:
            time.sleep(0.05)
            if not col.media_sync_status().active:
                break
    except Exception as e:
        if "sync cancelled" not in str(e):
            raise BridgeError("network", f"La colección se sincronizó, pero no los medios (imágenes): {e}") from e
    finally:
        os.chdir(cwd)
    return resultado


# ---------------------------------------------------------------- principal


def nombres_de_mazos(col) -> list[str]:
    """Los mazos normales de la colección (sin los filtrados ni el «Default» vacío), ordenados."""
    return sorted((d.name for d in col.decks.all_names_and_ids(skip_empty_default=True, include_filtered=False)), key=str.casefold)


def run(entrada: dict[str, Any]) -> dict[str, Any]:
    solo_mazos = entrada.get("op") == "decks"
    notas = entrada.get("notes", [] if solo_mazos else None)
    if not isinstance(notas, list):
        raise BridgeError("invalid", "Falta la lista de notas.")
    perfil: dict[str, Any] | None = None
    nombre_perfil: str | None = None
    if entrada.get("collectionPath"):
        ruta = str(entrada["collectionPath"])
    else:
        base = Path(entrada.get("baseDir") or default_base_dir()).expanduser()
        nombre_perfil, perfil = read_profile(base, entrada.get("profile"))
        ruta = str(base / nombre_perfil / "collection.anki2")
    if not os.path.isfile(ruta):
        raise BridgeError("no_profile", f"No existe la colección de Anki: {ruta}")

    col = open_collection(ruta)
    try:
        if solo_mazos:
            return {"profile": nombre_perfil, "collection": ruta, "decks": nombres_de_mazos(col)}
        w = Writer(col, str(entrada.get("deck") or DEFAULT_DECK), bool(entrada.get("dryRun")))
        for n in notas:
            try:
                w.apply(n)
            except BridgeError as e:
                if e.kind in ("no_notetype", "add_failed"):
                    raise
                w.failed.append({"identity": n.get("identity", "?"), "message": e.message})
            except Exception as e:
                w.failed.append({"identity": n.get("identity", "?"), "message": str(e)})
        for nombre in entrada.get("createDecks") or []:
            try:
                w.did(str(nombre))
            except Exception as e:
                w.failed.append({"identity": f"mazo:{nombre}", "message": str(e)})
        datos: dict[str, Any] = {
            "profile": nombre_perfil,
            "loggedIn": bool((perfil or {}).get("syncKey")) or bool(entrada.get("auth")),
            "collection": ruta,
            "deck": w.deck_name,
            "added": w.added,
            "updated": w.updated,
            "unchanged": w.unchanged,
            "moved": w.moved,
            "createdDecks": w.created_decks,
            "decks": [] if bool(entrada.get("dryRun")) else nombres_de_mazos(col),
            "failed": w.failed,
            "synced": False,
            "needsFullSync": None,
        }
        # Se sincroniza si hubo cambios ahora o si quedan cambios locales sin subir (una sincronización anterior falló o
        # no se permitió): así reintentar es repetir el mismo comando.
        pendientes = bool(col.db.scalar("select count() from notes where usn = -1") or col.db.scalar("select count() from cards where usn = -1"))
        cambios = w.added + w.updated + w.moved + len(w.created_decks) > 0 or pendientes
        if entrada.get("sync", True) and not entrada.get("dryRun") and (cambios or entrada.get("syncAlways")):
            datos.update(do_sync(col, perfil, entrada.get("auth"), entrada.get("fullSync"), lambda: _backup_forzado(col)))
        return datos
    finally:
        col.close()


def _backup_forzado(col) -> None:
    carpeta = Path(col.path).parent / "backups"
    carpeta.mkdir(exist_ok=True)
    col.create_backup(backup_folder=str(carpeta), force=True, wait_for_completion=True)


def main() -> None:
    # Lo que escriba Anki por la salida estándar no debe mezclarse con la respuesta
    salida = os.dup(1)
    os.dup2(2, 1)
    try:
        try:
            entrada = json.loads(sys.stdin.read() or "{}")
            respuesta: dict[str, Any] = {"ok": True, "data": run(entrada)}
        except BridgeError as e:
            respuesta = {"ok": False, "error": {"kind": e.kind, "message": e.message}}
        except ModuleNotFoundError as e:
            respuesta = {"ok": False, "error": {"kind": "no_anki_lib", "message": f"Falta la biblioteca de Anki para Python ({e.name}). Instálala con: pipx install apyanki"}}
        except Exception:  # los errores inesperados no devuelven su detalle (podría llevar datos del perfil)
            traceback.print_exc(file=sys.stderr)
            respuesta = {"ok": False, "error": {"kind": "unexpected", "message": "Error inesperado en el puente de Anki (el detalle está en la salida de errores)."}}
        os.write(salida, (json.dumps(respuesta, ensure_ascii=False) + "\n").encode("utf-8"))
    finally:
        os.close(salida)


if __name__ == "__main__":
    main()
