# -*- coding: utf-8 -*-
from odoo import fields, models


class ResConfigSettings(models.TransientModel):
    _inherit = 'res.config.settings'

    consultaperu_api_token = fields.Char(
        string='Consulta Perú API Token',
        config_parameter='autoclient_ruc.api_token',
        help='Token de autenticación para el servicio de consultaperuapi.com',
    )
