# -*- coding: utf-8 -*-
import logging

_logger = logging.getLogger(__name__)


def migrate(cr, version):
    """
    Desactiva vistas heredadas obsoletas en crm.lead y sale.order que aún referencien
    los campos antiguos eliminados en la unificación a campos x_* antes de validar
    las nuevas vistas XML.
    """
    cr.execute("""
        UPDATE ir_ui_view
        SET active = FALSE
        WHERE model IN ('crm.lead', 'sale.order')
          AND active = TRUE
          AND (
              arch_db::text LIKE '%condicion_pago_requerida%'
              OR arch_db::text LIKE '%tiempo_entrega_dias%'
              OR arch_db::text LIKE '%requiere_certificado_calidad%'
              OR arch_db::text LIKE '%contacto_tecnico%'
          )
        RETURNING id, name, model;
    """)
    deactivated = cr.fetchall()
    if deactivated:
        _logger.info("jilanquiri_custom pre-migrate: vistas obsoletas desactivadas: %s", deactivated)
