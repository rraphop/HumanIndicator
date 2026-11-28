from __future__ import annotations
import io
import json
import unittest
import urllib.error
import urllib.request
from datetime import date, datetime
from decimal import Decimal
from unittest.mock import patch

from collectors.base import CollectorError, HTTPTransport, SafeRedirectHandler
from collectors.remote_raw_collector import RemoteRawCollector
from collectors.krx_stock_collector import KRXStockCollector
from collectors.krx_derivatives_collector import KRXDerivativesCollector
from services.trading_calendar import SEOUL

class ReviewRegressionTests(unittest.TestCase):
    def test_redirect_drops_cross_origin_credentials_and_rejects_downgrade(self):
        handler = SafeRedirectHandler()
        request = urllib.request.Request('https://source.invalid/path', headers={'Authorization':'Bearer TEST','AUTH_KEY':'TEST_KEY'})
        forwarded = handler.redirect_request(request,None,302,'Found',{},'https://other.invalid/path')
        self.assertFalse(forwarded.has_header('Authorization'))
        self.assertFalse(forwarded.has_header('Auth_key'))
        with self.assertRaises(urllib.error.URLError):
            handler.redirect_request(request,None,302,'Found',{},'http://source.invalid/path')

    def test_ecos_key_and_bearer_token_are_redacted_from_failure(self):
        url='https://ecos.bok.or.kr/api/StatisticSearch/TEST_API_SECRET/json/kr/1/10/x'
        error=urllib.error.HTTPError(url,403,'denied',{},io.BytesIO(b'TEST_API_SECRET TEST_BEARER_SECRET'))
        transport=HTTPTransport()
        with patch.object(transport.opener,'open',side_effect=error):
            with self.assertRaises(CollectorError) as caught:
                transport.request(url,headers={'Authorization':'Bearer TEST_BEARER_SECRET'})
        error.close()
        payload=json.dumps(caught.exception.as_dict())
        self.assertNotIn('TEST_API_SECRET',payload)
        self.assertNotIn('TEST_BEARER_SECRET',payload)
        self.assertIn('REDACTED',payload)

    def test_raw_api_requires_https_and_preserves_series_metadata(self):
        with self.assertRaises(ValueError):RemoteRawCollector('http://external.invalid/data',bearer_token='TEST')
        class Transport:
            def request(self,url,**kwargs):
                return json.dumps([{'date':'2026-08-04','field':'ktb_total_return_index','value':100,
                                    'metadata':{'series_id':'AGGREGATE_TR'}}]).encode(),{},url
        result=RemoteRawCollector('https://external.invalid/data',transport=Transport()).collect(date(2026,8,4))
        self.assertEqual(result.records[0].metadata['series_id'],'AGGREGATE_TR')

    def test_excluded_stock_without_close_does_not_break_valid_universe(self):
        rows=[{'ISU_SRT_CD':'A','TDD_CLSPRC':'-','CMPPREVDD_PRC':'-'},
              {'ISU_SRT_CD':'B','TDD_CLSPRC':'100','CMPPREVDD_PRC':'1'}]
        result=KRXStockCollector.parse_quotes(rows,date(2026,8,4),excluded_codes={'A'})
        self.assertEqual(set(result),{'B'})
        self.assertEqual(result['B']['close'],100)

    def test_option_expiries_are_recorded_separately_and_mini_is_excluded(self):
        rows=[]
        for product,value in [('코스피200',100),('코스피200 위클리',200),('미니 코스피200',9000)]:
            for side in ['PUT','CALL']:
                rows.append({'PROD_NM':product,'RGHT_TP_NM':side,'ACC_TRDVAL':str(value),'EXP_DD':'20260806'})
        records=KRXDerivativesCollector().parse_rows(rows,date(2026,8,6),datetime(2026,8,6,19,tzinfo=SEOUL))
        self.assertEqual(records[0].value,Decimal(300))
        self.assertEqual(records[0].metadata['option_expiry_types'],['monthly','weekly'])
