# -*- coding: utf-8 -*-
import logging
import os
import re
import unicodedata
import requests

from odoo import api, models, _

_logger = logging.getLogger(__name__)

PERU_DEPARTMENTS = [
    'AMAZONAS', 'ANCASH', 'APURIMAC', 'AREQUIPA', 'AYACUCHO',
    'CAJAMARCA', 'CALLAO', 'CUSCO', 'HUANCAVELICA', 'HUANUCO',
    'ICA', 'JUNIN', 'LA LIBERTAD', 'LAMBAYEQUE', 'LIMA',
    'LORETO', 'MADRE DE DIOS', 'MOQUEGUA', 'PASCO', 'PIURA',
    'PUNO', 'SAN MARTIN', 'TACNA', 'TUMBES', 'UCAYALI',
]

INVALID_ADDR_VALUES = {'-', '--', '', 'null', 'none', 's/n'}


def _normalize_text(text):
    if not text:
        return ''
    nfkd = unicodedata.normalize('NFKD', str(text))
    return ''.join(c for c in nfkd if not unicodedata.combining(c)).strip().upper()


def _clean_vat_number(vat):
    """Limpia espacios, guiones y prefijo opcional 'PE' devolviendo solo los dígitos."""
    if not vat:
        return ''
    cleaned = str(vat).strip().upper()
    if cleaned.startswith('PE'):
        cleaned = cleaned[2:].strip()
    cleaned = re.sub(r'[\s\-]+', '', cleaned)
    return cleaned


def _valid_part(val):
    if val is None:
        return False
    s = str(val).strip()
    return bool(s) and s.lower() not in INVALID_ADDR_VALUES


class ResPartner(models.Model):
    _inherit = 'res.partner'

    def _get_consultaperu_api_token(self):
        token = self.env['ir.config_parameter'].sudo().get_param('autoclient_ruc.api_token')
        if not token:
            token = os.environ.get('CONSULTAPERU_API_TOKEN', '')
        return (token or '').strip()

    def _find_country_pe(self):
        """Busca el registro de Perú en res.country (base.pe o code == 'PE')."""
        try:
            country = self.env.ref('base.pe', raise_if_not_found=False)
            if country:
                return country
            return self.env['res.country'].search([('code', '=', 'PE')], limit=1)
        except Exception as e:
            _logger.warning("Error al buscar res.country PE: %s", e)
            return False

    def _find_identification_type(self, doc_kind, country_id=None):
        """
        Resuelve l10n_latam.identification.type para 'ruc' o 'dni'.
        Prioriza XML IDs oficiales de l10n_pe y hace fallback por código SUNAT o nombre.
        """
        if 'l10n_latam.identification.type' not in self.env:
            return False

        IdType = self.env['l10n_latam.identification.type']
        xmlid = 'l10n_pe.it_RUC' if doc_kind == 'ruc' else 'l10n_pe.it_DNI'
        rec = self.env.ref(xmlid, raise_if_not_found=False)
        if rec:
            return rec

        fields_info = IdType.fields_get()
        if 'l10n_pe_vat_code' in fields_info:
            pe_code = '6' if doc_kind == 'ruc' else '1'
            rec = IdType.search([('l10n_pe_vat_code', '=', pe_code)], limit=1)
            if rec:
                return rec

        target_name = 'RUC' if doc_kind == 'ruc' else 'DNI'
        domain = [('name', '=ilike', target_name)]
        if country_id:
            rec = IdType.search(domain + [('country_id', '=', country_id)], limit=1)
            if rec:
                return rec
        return IdType.search(domain, limit=1)

    def _is_compatible_id_type(self, doc_kind):
        """
        Solo omite la consulta automática si el usuario eligió explícitamente
        Pasaporte o Carnet de Extranjería. Para RUC, DNI, VAT genérico o vacío,
        permite consultar y actualizar automáticamente el tipo de documento.
        """
        if 'l10n_latam_identification_type_id' not in self._fields:
            return True
        id_type = self.l10n_latam_identification_type_id
        if not id_type:
            return True
        norm_name = _normalize_text(id_type.name)
        pe_code = str(getattr(id_type, 'l10n_pe_vat_code', '') or '').strip()
        if pe_code in ('4', '7'):
            return False
        if any(tok in norm_name for tok in ('PASAPORT', 'PASSPORT', 'EXTRANJER', 'FOREIGN')):
            return False
        return True

    def _find_state(self, dept_name=None, ubigeo=None, country_id=None):
        """
        Busca el departamento (res.country.state) primero por código de ubigeo (2 primeros dígitos),
        luego por =ilike y finalmente por nombre normalizado sin tildes.
        """
        State = self.env['res.country.state']
        domain_base = [('country_id', '=', country_id)] if country_id else []

        # 1. Código de departamento desde Ubigeo (2 primeros dígitos: ej '15' -> Lima)
        if ubigeo and len(str(ubigeo).strip()) >= 2:
            dept_code = str(ubigeo).strip()[:2]
            if dept_code.isdigit():
                try:
                    state = State.search(domain_base + [('code', '=', dept_code)], limit=1)
                    if state:
                        return state
                except Exception as e:
                    _logger.debug("Error buscando state por ubigeo[:2]='%s': %s", dept_code, e)

        if not dept_name:
            return False

        dept_str = str(dept_name).strip()
        dept_norm = _normalize_text(dept_str)

        # 2. Búsqueda por =ilike directo
        try:
            state = State.search(domain_base + [('name', '=ilike', dept_str)], limit=1)
            if state:
                return state
        except Exception as e:
            _logger.debug("Error en búsqueda por ilike de estado: %s", e)

        # 3. Búsqueda por normalización (insensible a tildes/mayúsculas)
        try:
            states = State.search(domain_base)
            for st in states:
                if _normalize_text(st.name) == dept_norm or _normalize_text(st.code) == dept_norm:
                    return st
            for st in states:
                norm_st = _normalize_text(st.name)
                if norm_st and (dept_norm in norm_st or norm_st in dept_norm):
                    return st
        except Exception as e:
            _logger.warning("Error en búsqueda normalizada de departamento: %s", e)

        return False

    def _find_city(self, ubigeo=None, provincia_name=None, state_id=None, country_id=None):
        """
        Busca la provincia/ciudad en res.city usando l10n_pe_code (4 dígitos del ubigeo)
        o por nombre de provincia filtrado por país/departamento.
        """
        if 'res.city' not in self.env:
            return False

        City = self.env['res.city']
        fields_info = City.fields_get()

        # 1. Por código SUNAT/INEI de provincia (4 primeros dígitos del ubigeo)
        if ubigeo and len(str(ubigeo).strip()) >= 4 and 'l10n_pe_code' in fields_info:
            prov_code = str(ubigeo).strip()[:4]
            if prov_code.isdigit():
                try:
                    city = City.search([('l10n_pe_code', '=', prov_code)], limit=1)
                    if city:
                        return city
                except Exception as e:
                    _logger.debug("Error buscando res.city por l10n_pe_code='%s': %s", prov_code, e)

        if not provincia_name:
            return False

        clean_prov = str(provincia_name).strip()
        domain = []
        if 'country_id' in fields_info and country_id:
            domain.append(('country_id', '=', country_id))
        if 'state_id' in fields_info and state_id:
            domain.append(('state_id', '=', state_id))

        # 2. Por nombre exacto case-insensitive
        try:
            city = City.search(domain + [('name', '=ilike', clean_prov)], limit=1)
            if city:
                return city
        except Exception as e:
            _logger.debug("Error buscando res.city por ilike '%s': %s", clean_prov, e)

        # 3. Por nombre normalizado sin tildes
        try:
            norm_prov = _normalize_text(clean_prov)
            for c in City.search(domain):
                if _normalize_text(c.name) == norm_prov:
                    return c
        except Exception as e:
            _logger.debug("Error en búsqueda normalizada de res.city: %s", e)

        return False

    def _find_district_record(self, ubigeo=None, district_name=None, city_id=None, state_id=None):
        """
        Busca el distrito en l10n_pe.res.city.district priorizando:
        1) Código de ubigeo exacto (6 dígitos).
        2) Nombre dentro de la provincia (city_id) o departamento (city_id.state_id)
           evitando colisiones entre distritos homónimos y sin truncar con limit=100.
        """
        model_name = 'l10n_pe.res.city.district'
        if model_name not in self.env:
            return False

        District = self.env[model_name]
        fields_info = District.fields_get()

        # 1. Búsqueda exacta por ubigeo (6 dígitos)
        if ubigeo:
            clean_ubigeo = str(ubigeo).strip()
            if clean_ubigeo.isdigit() and len(clean_ubigeo) == 6:
                for code_field in ('code', 'ubigeo', 'l10n_pe_code'):
                    if code_field in fields_info:
                        try:
                            rec = District.search([(code_field, '=', clean_ubigeo)], limit=1)
                            if rec:
                                return rec
                        except Exception as e:
                            _logger.debug("Error buscando distrito por %s='%s': %s", code_field, clean_ubigeo, e)

        if not district_name:
            return False

        clean_name = str(district_name).strip()
        norm_dist = _normalize_text(clean_name)

        # Construir dominios jerárquicos (de más específico a más general)
        candidate_domains = []
        if city_id and 'city_id' in fields_info:
            candidate_domains.append([('city_id', '=', city_id)])
        if state_id and 'city_id' in fields_info:
            candidate_domains.append([('city_id.state_id', '=', state_id)])
        candidate_domains.append([])

        for dom in candidate_domains:
            try:
                rec = District.search(dom + [('name', '=ilike', clean_name)], limit=1)
                if rec:
                    return rec
            except Exception as e:
                _logger.debug("Error buscando distrito ilike '%s': %s", clean_name, e)

            try:
                for r in District.search(dom):
                    if _normalize_text(r.name) == norm_dist:
                        return r
            except Exception as e:
                _logger.debug("Error buscando distrito normalizado '%s': %s", clean_name, e)

        return False

    def _resolve_location_vals(self, ubigeo=None, distrito=None, provincia=None, departamento=None, country=None):
        """
        Resuelve consistentemente departamento (state_id), provincia (city_id / city),
        distrito (l10n_pe_district) y ubigeo (zip) para el partner.
        """
        vals = {}
        self_fields = self._fields
        country_id = country.id if country else False

        # 1. Departamento inicial (ubigeo[:2] o texto)
        state_rec = self._find_state(dept_name=departamento, ubigeo=ubigeo, country_id=country_id)

        # 2. Provincia inicial (ubigeo[:4] o texto)
        city_rec = self._find_city(
            ubigeo=ubigeo,
            provincia_name=provincia,
            state_id=state_rec.id if state_rec else False,
            country_id=country_id,
        )
        if city_rec and not state_rec and getattr(city_rec, 'state_id', False):
            state_rec = city_rec.state_id

        # 3. Distrito (ubigeo 6 dígitos o texto filtrado por provincia/departamento)
        district_rec = self._find_district_record(
            ubigeo=ubigeo,
            district_name=distrito,
            city_id=city_rec.id if city_rec else False,
            state_id=state_rec.id if state_rec else False,
        )

        # Inferencia jerárquica desde el distrito encontrado (máxima precisión)
        if district_rec:
            if getattr(district_rec, 'city_id', False):
                city_rec = district_rec.city_id
                if getattr(city_rec, 'state_id', False):
                    state_rec = city_rec.state_id
            if not ubigeo and getattr(district_rec, 'code', False):
                code_str = str(district_rec.code).strip()
                if code_str.isdigit() and len(code_str) == 6:
                    ubigeo = code_str

        # Asignar departamento
        if state_rec:
            vals['state_id'] = state_rec.id

        # Asignar provincia (city_id y campo char city)
        if city_rec:
            if 'city_id' in self_fields:
                vals['city_id'] = city_rec.id
            vals['city'] = city_rec.name
        elif provincia:
            vals['city'] = str(provincia).strip().title()
        elif distrito and 'l10n_pe_district' not in self_fields:
            vals['city'] = str(distrito).strip().title()

        # Asignar distrito (Many2one de l10n_pe o alternativas personalizadas si existieran)
        if district_rec:
            for d_field in ('l10n_pe_district', 'l10n_pe_district_id', 'district_id'):
                if d_field in self_fields:
                    f_obj = self_fields[d_field]
                    if f_obj.type == 'many2one' and f_obj.comodel_name == district_rec._name:
                        vals[d_field] = district_rec.id
                    elif f_obj.type == 'char':
                        vals[d_field] = district_rec.name
        elif distrito:
            for d_field in ('l10n_pe_district_id', 'district_id'):
                if d_field in self_fields and self_fields[d_field].type == 'char':
                    vals[d_field] = str(distrito).strip().title()

        # Asignar código postal / Ubigeo (6 dígitos)
        if ubigeo:
            vals['zip'] = str(ubigeo).strip()

        return vals

    def _process_address_dict(self, addr_dict):
        """
        Procesa dirección estructurada tipo JSON SUNAT.
        Devuelve (street, street2, distrito, provincia, departamento, ubigeo).
        """
        via_parts = []
        tipo_via = addr_dict.get('tipo_via') or addr_dict.get('tipoVia')
        nom_via = addr_dict.get('nom_via') or addr_dict.get('nombre_via') or addr_dict.get('nombreVia')
        if _valid_part(tipo_via) or _valid_part(nom_via):
            via_parts.append(' '.join(str(p).strip() for p in (tipo_via, nom_via) if _valid_part(p)))

        labeled_keys = [
            (('nro', 'numero'), 'NRO.'),
            (('mza', 'manzana'), 'MZA.'),
            (('lote',), 'LOTE.'),
            (('dpto', 'departamento_dir'), 'DPTO.'),
            (('interior',), 'INT.'),
            (('km', 'kilometro'), 'KM.'),
        ]
        for keys, prefix in labeled_keys:
            val = next((addr_dict.get(k) for k in keys if _valid_part(addr_dict.get(k))), None)
            if val:
                via_parts.append(f"{prefix} {str(val).strip()}")

        street = ' '.join(via_parts).strip()

        tipo_zona = addr_dict.get('tipo_zona') or addr_dict.get('codigo_zona')
        nom_zona = addr_dict.get('nom_zona') or addr_dict.get('nombre_zona') or addr_dict.get('urbanizacion')
        zona_parts = [str(p).strip() for p in (tipo_zona, nom_zona) if _valid_part(p)]
        street2 = ' '.join(zona_parts).strip()

        distrito = addr_dict.get('distrito')
        provincia = addr_dict.get('provincia')
        departamento = addr_dict.get('departamento')
        ubigeo = addr_dict.get('ubigeo') or addr_dict.get('cod_ubigeo')

        return street, street2, distrito, provincia, departamento, ubigeo

    def _process_address_string(self, raw_addr):
        """
        Procesa dirección unificada tipo SUNAT.
        Ejemplo: "CAL. 33 MZA. G11 LOTE. 26 URB. LOS CEDROS DE VILLA LIMA - LIMA - CHORRILLOS"
        Devuelve (street, street2, distrito, provincia, departamento).
        """
        street = ''
        street2 = ''
        distrito = ''
        provincia = ''
        departamento = ''

        raw_clean = str(raw_addr or '').strip()
        if not raw_clean or raw_clean.lower() in INVALID_ADDR_VALUES:
            return '', '', '', '', ''

        parts = [p.strip() for p in raw_clean.split(' - ') if p.strip()]
        main_part = raw_clean

        if len(parts) >= 3:
            distrito = parts[-1]
            provincia = parts[-2]
            main_part = ' - '.join(parts[:-2]).strip()
        elif len(parts) == 2:
            distrito = parts[-1]
            main_part = parts[0]
        elif len(parts) == 1:
            main_part = parts[0]

        # Extraer Departamento al final de main_part o coincidencia oficial (tolerante a tildes)
        norm_main = _normalize_text(main_part)
        for dept in sorted(PERU_DEPARTMENTS, key=len, reverse=True):
            pattern = r'\b' + re.escape(dept) + r'\b'
            if re.search(pattern, norm_main):
                departamento = dept
                # Construir patrón tolerante a vocales acentuadas para limpiar main_part sin dañar nombres de calles
                accent_map = {'A': '[AÁ]', 'E': '[EÉ]', 'I': '[IÍ]', 'O': '[OÓ]', 'U': '[UÚÜ]'}
                accent_pat = r'\b' + ''.join(accent_map.get(ch, re.escape(ch)) for ch in dept) + r'\b'
                matches = list(re.finditer(accent_pat, main_part, flags=re.IGNORECASE))
                if matches:
                    last_m = matches[-1]
                    main_part = (main_part[:last_m.start()] + main_part[last_m.end():]).strip()
                break

        if not departamento and provincia:
            norm_prov = _normalize_text(provincia)
            if norm_prov in PERU_DEPARTMENTS:
                departamento = norm_prov

        # Separar Urbanización / Zona para street2
        urb_regex = re.compile(
            r'\b(URB\.?|URBANIZACION|RESIDENCIAL|ASOCIACION|ASOC\.?|A\.H\.?|C\.H\.?|P\.J\.?|FUNDO|FND\.|Z\.I\.|COOP\.?)\b',
            re.IGNORECASE,
        )
        match = urb_regex.search(main_part)
        if match:
            street = main_part[:match.start()].strip(' ,-')
            street2 = main_part[match.start():].strip(' ,-')
        else:
            street = main_part.strip(' ,-')

        if not street:
            street = main_part.strip(' ,-') or raw_clean

        return street, street2, distrito, provincia, departamento

    def _extract_address_components(self, data):
        """Extrae (street, street2, distrito, provincia, departamento, ubigeo) desde el JSON de la API."""
        ubigeo_raw = (
            data.get('ubigeo')
            or data.get('ubigeo_sunat')
            or data.get('ubigeo_reniec')
            or data.get('cod_ubigeo')
        )
        ubigeo_val = (
            str(ubigeo_raw).strip()
            if ubigeo_raw and str(ubigeo_raw).strip().isdigit() and len(str(ubigeo_raw).strip()) == 6
            else None
        )

        dir_raw = (
            data.get('direccion')
            or data.get('direccion_completa')
            or data.get('domicilio_fiscal')
            or data.get('direccion_fiscal')
            or data.get('direccionFiscal')
            or data.get('domicilio')
        )

        street = ''
        street2 = ''
        distrito = data.get('distrito')
        provincia = data.get('provincia')
        departamento = data.get('departamento')

        if isinstance(dir_raw, dict):
            st, st2, dist_d, prov_d, dep_d, ubg_d = self._process_address_dict(dir_raw)
            street, street2 = st, st2
            distrito = distrito or dist_d
            provincia = provincia or prov_d
            departamento = departamento or dep_d
            if ubg_d and not ubigeo_val and str(ubg_d).strip().isdigit() and len(str(ubg_d).strip()) == 6:
                ubigeo_val = str(ubg_d).strip()
        elif isinstance(dir_raw, str) and _valid_part(dir_raw):
            st, st2, dist_s, prov_s, dep_s = self._process_address_string(dir_raw)
            street, street2 = st, st2
            distrito = distrito or dist_s
            provincia = provincia or prov_s
            departamento = departamento or dep_s

        # Fallback si la API trajo campos estructurados en el primer nivel del JSON
        if not street and any(data.get(k) for k in ('tipo_via', 'nom_via', 'nombre_via')):
            st, st2, dist_t, prov_t, dep_t, ubg_t = self._process_address_dict(data)
            street = street or st
            street2 = street2 or st2
            distrito = distrito or dist_t
            provincia = provincia or prov_t
            departamento = departamento or dep_t
            if ubg_t and not ubigeo_val and str(ubg_t).strip().isdigit() and len(str(ubg_t).strip()) == 6:
                ubigeo_val = str(ubg_t).strip()

        # Garantía: street nunca queda vacío si la API devolvió alguna dirección válida
        if not street and dir_raw:
            if isinstance(dir_raw, str) and _valid_part(dir_raw):
                street = dir_raw.strip()
            elif isinstance(dir_raw, dict):
                dict_vals = [str(v).strip() for v in dir_raw.values() if _valid_part(v)]
                street = ' '.join(dict_vals)

        return street, street2, distrito, provincia, departamento, ubigeo_val

    def _fetch_consultaperu_vals(self, vat_clean):
        """
        Consulta la API de consultaperuapi.com para un DNI (8 dígitos) o RUC (11 dígitos)
        y devuelve (vals_dict, error_message).
        """
        if not vat_clean or not vat_clean.isdigit() or len(vat_clean) not in (8, 11):
            return {}, None

        pe_country = self._find_country_pe()
        token = self._get_consultaperu_api_token()
        if not token:
            _logger.warning("autoclient_ruc.api_token no configurado; omitiendo consulta para %s", vat_clean)
            return {}, _("Configure el API Token de Consulta Perú en Ajustes → Consulta Perú.")
        headers = {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
        }
        vals = {'vat': vat_clean}
        if pe_country:
            vals['country_id'] = pe_country.id

        # ---------------------------------------------------------
        # Consulta DNI (8 dígitos)
        # ---------------------------------------------------------
        if len(vat_clean) == 8:
            url = 'https://api.consultaperuapi.com/api/v1/consultas-dni'
            payload = {'token': token, 'dni': vat_clean}
            try:
                _logger.info("Iniciando consulta DNI para %s", vat_clean)
                response = requests.post(url, json=payload, headers=headers, timeout=12)
                _logger.info("Respuesta DNI [%s]: Status %s", vat_clean, response.status_code)

                if response.status_code != 200:
                    _logger.warning("Error consultando DNI %s: HTTP %s - %s", vat_clean, response.status_code, response.text)
                    return {}, _("No se pudo consultar el DNI %s (HTTP %s).") % (vat_clean, response.status_code)

                res_json = response.json()
                if isinstance(res_json, dict) and res_json.get('success') is False:
                    msg = res_json.get('message') or _("DNI no encontrado en RENIEC.")
                    return {}, msg

                raw_data = res_json.get('data') if isinstance(res_json, dict) else None
                data = raw_data if isinstance(raw_data, dict) else (res_json if isinstance(res_json, dict) else {})

                # 1. Nombre completo
                nombres = data.get('nombres') or data.get('nombres_completos') or ''
                ap_pat = data.get('apellidoPaterno') or data.get('apellido_paterno') or ''
                ap_mat = data.get('apellidoMaterno') or data.get('apellido_materno') or ''
                full_name = ' '.join(filter(None, [nombres, ap_pat, ap_mat])).strip()
                if not full_name:
                    full_name = (
                        data.get('nombreCompleto')
                        or data.get('nombre_completo')
                        or data.get('nombre')
                        or ''
                    ).strip()
                if full_name:
                    vals['name'] = full_name

                # 2. Tipo de contacto y tipo de documento (DNI)
                vals['is_company'] = False
                vals['company_type'] = 'person'
                id_type = self._find_identification_type('dni', country_id=pe_country.id if pe_country else None)
                if id_type and 'l10n_latam_identification_type_id' in self._fields:
                    vals['l10n_latam_identification_type_id'] = id_type.id

                # 3. Dirección y ubicación geográfica
                street, street2, distrito, provincia, departamento, ubigeo_val = self._extract_address_components(data)
                if street:
                    vals['street'] = street
                if street2:
                    vals['street2'] = street2

                vals.update(self._resolve_location_vals(
                    ubigeo=ubigeo_val,
                    distrito=distrito,
                    provincia=provincia,
                    departamento=departamento,
                    country=pe_country,
                ))
                return vals, None

            except requests.exceptions.RequestException as e:
                _logger.warning("Error de conexión consultando DNI %s: %s", vat_clean, e)
                return {}, _("No se pudo conectar con el servicio de consulta DNI.")
            except Exception as e:
                _logger.exception("Excepción no controlada en consulta DNI %s: %s", vat_clean, e)
                return {}, _("Ocurrió un error al procesar la respuesta de DNI.")

        # ---------------------------------------------------------
        # Consulta RUC (11 dígitos)
        # ---------------------------------------------------------
        url = 'https://api.consultaperuapi.com/api/v1/consultas'
        payload = {'token': token, 'ruc': vat_clean}
        try:
            _logger.info("Iniciando consulta RUC para %s", vat_clean)
            response = requests.post(url, json=payload, headers=headers, timeout=12)
            _logger.info("Respuesta RUC [%s]: Status %s", vat_clean, response.status_code)

            if response.status_code != 200:
                _logger.warning("Error consultando RUC %s: HTTP %s - %s", vat_clean, response.status_code, response.text)
                return {}, _("No se pudo consultar el RUC %s (HTTP %s).") % (vat_clean, response.status_code)

            res_json = response.json()
            if isinstance(res_json, dict) and res_json.get('success') is False:
                msg = res_json.get('message') or _("RUC no encontrado en SUNAT.")
                return {}, msg

            raw_data = res_json.get('data') if isinstance(res_json, dict) else None
            data = raw_data if isinstance(raw_data, dict) else (res_json if isinstance(res_json, dict) else {})
            _logger.info(
                "Datos RUC parseados: %s",
                {k: data.get(k) for k in ('ruc', 'razon_social', 'razonSocial', 'ubigeo', 'estado', 'condicion') if k in data},
            )

            # 1. Nombre / Razón Social
            razon_social = (
                data.get('razonSocial')
                or data.get('razon_social')
                or data.get('nombre_o_razon_social')
                or data.get('denominacion')
                or data.get('nombre')
            )
            if razon_social and str(razon_social).strip():
                vals['name'] = str(razon_social).strip()

            # 2. Tipo de contacto (20 -> Empresa; 10/15/17 -> Persona Natural)
            if vat_clean.startswith('20'):
                vals['is_company'] = True
                vals['company_type'] = 'company'
            elif vat_clean.startswith(('10', '15', '17')):
                vals['is_company'] = False
                vals['company_type'] = 'person'

            # 3. Tipo de documento (RUC)
            id_type = self._find_identification_type('ruc', country_id=pe_country.id if pe_country else None)
            if id_type and 'l10n_latam_identification_type_id' in self._fields:
                vals['l10n_latam_identification_type_id'] = id_type.id

            # 4. Notas SUNAT (Estado, Condición y datos adicionales si vienen en el JSON)
            estado_sunat = data.get('estado') or data.get('estado_del_contribuyente') or data.get('estado_contribuyente') or '-'
            condicion_sunat = data.get('condicion') or data.get('condicion_de_domicilio') or data.get('condicion_domicilio') or '-'
            comment_parts = [f"Estado SUNAT: {estado_sunat}", f"Condición SUNAT: {condicion_sunat}"]

            nombre_comercial = data.get('nombre_comercial') or data.get('nombreComercial')
            if _valid_part(nombre_comercial):
                comment_parts.append(f"Nombre Comercial: {str(nombre_comercial).strip()}")

            tipo_contrib = data.get('tipo_contribuyente') or data.get('tipo')
            if _valid_part(tipo_contrib):
                comment_parts.append(f"Tipo: {str(tipo_contrib).strip()}")

            if data.get('es_agente_retencion'):
                comment_parts.append("Agente de Retención: Sí")
            if data.get('es_buen_contribuyente'):
                comment_parts.append("Buen Contribuyente: Sí")

            vals['comment'] = ' | '.join(comment_parts)

            # 5. Dirección y ubicación geográfica
            street, street2, distrito, provincia, departamento, ubigeo_val = self._extract_address_components(data)
            if street:
                vals['street'] = street
            if street2:
                vals['street2'] = street2

            vals.update(self._resolve_location_vals(
                ubigeo=ubigeo_val,
                distrito=distrito,
                provincia=provincia,
                departamento=departamento,
                country=pe_country,
            ))

            return vals, None

        except requests.exceptions.RequestException as e:
            _logger.warning("Error de conexión consultando RUC %s: %s", vat_clean, e)
            return {}, _("No se pudo conectar con el servicio de consulta RUC (SUNAT).")
        except Exception as e:
            _logger.exception("Excepción no controlada en consulta RUC %s: %s", vat_clean, e)
            return {}, _("Ocurrió un error al procesar la respuesta de SUNAT.")

    def _apply_consultaperu_onchange(self, vat_clean):
        vals, error_msg = self._fetch_consultaperu_vals(vat_clean)
        if vals:
            # Asignar en orden jerárquico para respetar onchanges encadenados de Odoo 19
            ordered_keys = [
                'vat',
                'is_company',
                'company_type',
                'name',
                'country_id',
                'l10n_latam_identification_type_id',
                'state_id',
                'city_id',
                'city',
                'l10n_pe_district',
                'zip',
                'street',
                'street2',
                'comment',
            ]
            for field_name in ordered_keys:
                if field_name in vals and field_name in self._fields:
                    self[field_name] = vals[field_name]
            for field_name, value in vals.items():
                if field_name not in ordered_keys and field_name in self._fields:
                    self[field_name] = value
        elif error_msg:
            return {
                'warning': {
                    'title': _('Consulta SUNAT / RENIEC'),
                    'message': error_msg,
                }
            }

    @api.onchange('vat', 'l10n_latam_identification_type_id')
    def _onchange_vat_consultaperu(self):
        if not self.vat:
            return

        vat_clean = _clean_vat_number(self.vat)
        if not vat_clean.isdigit() or len(vat_clean) not in (8, 11):
            return

        doc_kind = 'ruc' if len(vat_clean) == 11 else 'dni'
        if not self._is_compatible_id_type(doc_kind):
            return

        return self._apply_consultaperu_onchange(vat_clean)

    @api.onchange('name')
    def _onchange_name_ruc_consultaperu(self):
        """
        Si el usuario escribe un RUC peruano de 11 dígitos directamente en el campo Nombre
        (cuando Número de Identificación aún está vacío), lo mueve a vat y autocompleta todo.
        """
        if self.vat or not self.name:
            return
        candidate = _clean_vat_number(self.name)
        if candidate.isdigit() and len(candidate) == 11 and candidate.startswith(('10', '15', '17', '20')):
            return self._apply_consultaperu_onchange(candidate)

    @api.onchange('city_id')
    def _onchange_city_id(self):
        """
        Evita que base_address_extended._onchange_city_id borre el Ubigeo (zip)
        durante la segunda pasada de onchange en Odoo 19, ya que res.city en Perú
        no define zipcode (el ubigeo de 6 dígitos pertenece al distrito).
        """
        prev_zip = self.zip
        parent_fn = getattr(super(), '_onchange_city_id', None)
        res = parent_fn() if callable(parent_fn) else None
        if self.city_id and not self.zip:
            district_code = (
                getattr(self, 'l10n_pe_district', False)
                and getattr(self.l10n_pe_district, 'code', False)
            )
            if district_code and str(district_code).strip().isdigit() and len(str(district_code).strip()) == 6:
                self.zip = str(district_code).strip()
            elif prev_zip:
                self.zip = prev_zip
        return res

    @api.onchange('l10n_pe_district')
    def _onchange_l10n_pe_district_ubigeo(self):
        if 'l10n_pe_district' in self._fields and self.l10n_pe_district:
            code = str(getattr(self.l10n_pe_district, 'code', '') or '').strip()
            if code.isdigit() and len(code) == 6:
                self.zip = code

    def action_consult_sunat(self):
        """Botón manual para consultar o actualizar datos del contacto desde SUNAT/RENIEC."""
        for partner in self:
            vat_clean = _clean_vat_number(partner.vat)
            if not vat_clean.isdigit() or len(vat_clean) not in (8, 11):
                continue
            vals, error_msg = partner._fetch_consultaperu_vals(vat_clean)
            if vals:
                valid_vals = {k: v for k, v in vals.items() if k in partner._fields}
                partner.write(valid_vals)
            elif error_msg:
                return {
                    'type': 'ir.actions.client',
                    'tag': 'display_notification',
                    'params': {
                        'title': _('Consulta SUNAT / RENIEC'),
                        'message': error_msg,
                        'type': 'warning',
                        'sticky': False,
                    },
                }
        return True

    @api.model_create_multi
    def create(self, vals_list):
        """
        Respaldo automático al crear contactos (por ejemplo, creación rápida desde CRM/Ventas
        o guardado directo sin disparar onchange): si solo se ingresó RUC/DNI sin dirección
        o con el nombre vacío/igual al RUC, autocompleta todos los datos desde SUNAT/RENIEC.
        """
        if not self.env.context.get('skip_consultaperu_autofill'):
            for vals in vals_list:
                raw_vat = vals.get('vat')
                raw_name = (vals.get('name') or '').strip()

                # Si alguien escribió solo el RUC en el campo Nombre (ej. creación rápida en CRM/Ventas)
                if not raw_vat and raw_name:
                    candidate = _clean_vat_number(raw_name)
                    if candidate.isdigit() and len(candidate) == 11:
                        raw_vat = candidate

                if not raw_vat:
                    continue

                vat_clean = _clean_vat_number(raw_vat)
                if not vat_clean.isdigit() or len(vat_clean) not in (8, 11):
                    continue

                if vals.get('parent_id'):
                    continue

                needs_autofill = (
                    not raw_name
                    or _clean_vat_number(raw_name) == vat_clean
                    or (not vals.get('street') and not vals.get('state_id') and not vals.get('city_id'))
                )
                if not needs_autofill:
                    continue

                fetched_vals, _err = self._fetch_consultaperu_vals(vat_clean)
                if fetched_vals:
                    for key, value in fetched_vals.items():
                        if key not in self._fields:
                            continue
                        if key == 'name' and (not raw_name or _clean_vat_number(raw_name) == vat_clean):
                            vals[key] = value
                        elif key in ('vat', 'is_company', 'company_type', 'l10n_latam_identification_type_id'):
                            vals[key] = value
                        elif not vals.get(key):
                            vals[key] = value

        return super().create(vals_list)
